// Package replica keeps a read-only copy of every peer node's history (1-minute rollups + incidents)
// on this node, so the history of a node that is down or unreachable can still be read from another one.
//
// Layout (state dir):
//
//	peers.json                      peers this node pulls from (host, port, read-only token; 0600)
//	replicas/<nodeId>/manifest.json last manifest received from that peer (targets, names, versions)
//	replicas/<nodeId>/rollup-*.jsonl byte-for-byte copies of the peer's rollup files (append-only)
//	replicas/<nodeId>/incidents.json  last incident list from that peer
//
// Rollup files are append-only, so a sync is an offset-based tail fetch: tiny and cheap.
package replica

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"imonitord/internal/config"
	"imonitord/internal/store"
)

const (
	SyncEvery       = 5 * time.Minute
	MaxPeers        = 16
	ChunkBytes      = 1 << 20   // max bytes per file request
	MaxReplicaBytes = 512 << 20 // refuse to grow one peer's replica beyond this
	headBytes       = 1024      // prefix hashed to detect a rewritten file
	MaxIncidents    = 10000
)

var (
	fileRe   = regexp.MustCompile(`^rollup-[0-9]{8}\.jsonl$`)
	nodeIDRe = regexp.MustCompile(`^[0-9a-fA-F-]{8,64}$`)
)

// ValidNodeID guards path construction.
func ValidNodeID(id string) bool { return nodeIDRe.MatchString(id) }

// Peer is a node this agent replicates from.
type Peer struct {
	NodeID  string `json:"nodeId"`
	Name    string `json:"name"`
	Host    string `json:"host"`
	Port    int    `json:"port"`
	Token   string `json:"token"`
	AddedAt int64  `json:"addedAt"`
}

// PeerStatus is what the API reports about a peer (never the token).
type PeerStatus struct {
	NodeID      string `json:"nodeId"`
	Name        string `json:"name"`
	Host        string `json:"host"`
	Port        int    `json:"port"`
	AddedAt     int64  `json:"addedAt"`
	LastTryAt   int64  `json:"lastTryAt"`
	LastOKAt    int64  `json:"lastOkAt"`
	LastError   string `json:"lastError"`
	DataThrough int64  `json:"dataThrough"` // newest rollup minute held
	Bytes       int64  `json:"bytes"`
	Version     string `json:"version,omitempty"`
}

// Info describes one replica held here (served to the app).
type Info struct {
	NodeID      string          `json:"nodeId"`
	Name        string          `json:"name"`
	SyncedAt    int64           `json:"syncedAt"`
	DataThrough int64           `json:"dataThrough"`
	Bytes       int64           `json:"bytes"`
	Version     string          `json:"version,omitempty"`
	Targets     []config.Target `json:"targets"`
}

// FileInfo / Manifest are served by the origin (and by a holder for its copy).
type FileInfo struct {
	Name string `json:"name"`
	Size int64  `json:"size"`
	Head string `json:"head,omitempty"` // sha256 of the first 1024 bytes when size >= 1024
}

type Manifest struct {
	Service             string          `json:"service"`
	NodeID              string          `json:"nodeId"`
	NodeName            string          `json:"nodeName"`
	Version             string          `json:"version"`
	Now                 int64           `json:"now"`
	RetentionRollupDays int             `json:"retentionRollupDays"`
	Targets             []config.Target `json:"targets"`
	Files               []FileInfo      `json:"files"`
	DataThrough         int64           `json:"dataThrough"`
}

// Manager owns peers.json, the replica directories and the sync loop.
type Manager struct {
	stateDir string
	selfID   string
	days     func() int // local rollup retention

	mu      sync.Mutex
	peers   []Peer
	status  map[string]*PeerStatus
	stores  map[string]*store.Store
	client  *http.Client
	trigger chan struct{}
	now     func() time.Time
}

func NewManager(stateDir, selfID string, retentionDays func() int) *Manager {
	m := &Manager{
		stateDir: stateDir, selfID: selfID, days: retentionDays,
		status: map[string]*PeerStatus{}, stores: map[string]*store.Store{},
		client:  &http.Client{Timeout: 45 * time.Second},
		trigger: make(chan struct{}, 1),
		now:     time.Now,
	}
	m.loadPeers()
	return m
}

func (m *Manager) peersPath() string       { return filepath.Join(m.stateDir, "peers.json") }
func (m *Manager) repDir(id string) string { return filepath.Join(m.stateDir, "replicas", id) }
func (m *Manager) retention() int {
	if d := m.days(); d > 0 {
		return d
	}
	return 60
}

func (m *Manager) loadPeers() {
	data, err := os.ReadFile(m.peersPath())
	if err != nil {
		return
	}
	var f struct {
		Peers []Peer `json:"peers"`
	}
	if json.Unmarshal(data, &f) != nil {
		log.Printf("replica: peers.json unreadable; ignoring")
		return
	}
	for _, p := range f.Peers {
		if ValidNodeID(p.NodeID) && p.Host != "" {
			m.peers = append(m.peers, p)
		}
	}
}

func (m *Manager) savePeersLocked() error {
	data, err := json.MarshalIndent(struct {
		Peers []Peer `json:"peers"`
	}{m.peers}, "", " ")
	if err != nil {
		return err
	}
	return config.WriteFileAtomic(m.peersPath(), append(data, '\n'), 0o600)
}

// SetPeer adds or updates a peer and schedules an immediate sync.
func (m *Manager) SetPeer(p Peer) error {
	if !ValidNodeID(p.NodeID) {
		return errors.New("invalid nodeId")
	}
	if p.NodeID == m.selfID {
		return errors.New("a node cannot replicate itself")
	}
	if p.Port < 1 || p.Port > 65535 {
		p.Port = 7878
	}
	if h := strings.TrimSpace(p.Host); h == "" || strings.ContainsAny(h, "/?#@ ") {
		return errors.New("invalid host")
	}
	if len(p.Token) < 16 || len(p.Token) > 200 {
		return errors.New("invalid token")
	}
	if len(p.Name) > 100 {
		p.Name = p.Name[:100]
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	found := false
	for i := range m.peers {
		if m.peers[i].NodeID == p.NodeID {
			p.AddedAt = m.peers[i].AddedAt
			m.peers[i] = p
			found = true
		}
	}
	if !found {
		if len(m.peers) >= MaxPeers {
			return fmt.Errorf("too many peers (max %d)", MaxPeers)
		}
		p.AddedAt = m.now().Unix()
		m.peers = append(m.peers, p)
	}
	delete(m.status, p.NodeID) // forget the old error
	if err := m.savePeersLocked(); err != nil {
		return err
	}
	m.Kick()
	return nil
}

// RemovePeer stops syncing from a peer; purge also deletes the stored copy.
func (m *Manager) RemovePeer(id string, purge bool) (bool, error) {
	if !ValidNodeID(id) {
		return false, errors.New("invalid nodeId")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	idx := -1
	for i, p := range m.peers {
		if p.NodeID == id {
			idx = i
		}
	}
	if idx < 0 && !purge {
		return false, nil
	}
	if idx >= 0 {
		m.peers = append(m.peers[:idx:idx], m.peers[idx+1:]...)
		if err := m.savePeersLocked(); err != nil {
			return true, err
		}
	}
	delete(m.status, id)
	delete(m.stores, id)
	if purge {
		os.RemoveAll(m.repDir(id))
	}
	return idx >= 0, nil
}

// Kick requests an immediate sync round.
func (m *Manager) Kick() {
	select {
	case m.trigger <- struct{}{}:
	default:
	}
}

// Run is the sync loop; it returns when ctx ends.
func (m *Manager) Run(ctx context.Context) {
	t := time.NewTicker(SyncEvery)
	defer t.Stop()
	select { // first round shortly after start so a restarted agent catches up fast
	case <-time.After(20 * time.Second):
	case <-ctx.Done():
		return
	}
	for {
		m.SyncAll(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-m.trigger:
		}
	}
}

// SyncAll syncs every peer once, sequentially.
func (m *Manager) SyncAll(ctx context.Context) {
	m.mu.Lock()
	peers := append([]Peer(nil), m.peers...)
	m.mu.Unlock()
	for _, p := range peers {
		if ctx.Err() != nil {
			return
		}
		err := m.syncPeer(ctx, p)
		m.mu.Lock()
		st := m.statusLocked(p)
		st.LastTryAt = m.now().Unix()
		if err != nil {
			st.LastError = err.Error()
			log.Printf("replica: %s (%s): %v", p.Name, p.Host, err)
		} else {
			st.LastError = ""
			st.LastOKAt = st.LastTryAt
		}
		m.mu.Unlock()
	}
}

func (m *Manager) statusLocked(p Peer) *PeerStatus {
	st := m.status[p.NodeID]
	if st == nil {
		st = &PeerStatus{}
		m.status[p.NodeID] = st
	}
	st.NodeID, st.Name, st.Host, st.Port, st.AddedAt = p.NodeID, p.Name, p.Host, p.Port, p.AddedAt
	return st
}

// Peers returns status for every configured peer.
func (m *Manager) Peers() []PeerStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]PeerStatus, 0, len(m.peers))
	for _, p := range m.peers {
		st := *m.statusLocked(p)
		if st.LastOKAt == 0 { // survive restarts: the files tell us how fresh the copy is
			if mf, ok := m.readManifest(p.NodeID); ok {
				st.LastOKAt = mf.Now
				st.Version = mf.Version
			}
		}
		st.DataThrough, st.Bytes = m.dirStats(p.NodeID)
		out = append(out, st)
	}
	return out
}

func (m *Manager) dirStats(id string) (through, bytes int64) {
	files := rollupFiles(m.repDir(id))
	for _, fi := range files {
		bytes += fi.Size
	}
	if len(files) > 0 {
		through = tailT(filepath.Join(m.repDir(id), files[len(files)-1].Name))
	}
	return
}

func (m *Manager) readManifest(id string) (Manifest, bool) {
	var mf Manifest
	data, err := os.ReadFile(filepath.Join(m.repDir(id), "manifest.json"))
	if err != nil || json.Unmarshal(data, &mf) != nil {
		return mf, false
	}
	return mf, true
}

// Replicas lists the copies held here.
func (m *Manager) Replicas() []Info {
	entries, _ := os.ReadDir(filepath.Join(m.stateDir, "replicas"))
	var out []Info
	for _, e := range entries {
		if !e.IsDir() || !ValidNodeID(e.Name()) {
			continue
		}
		mf, ok := m.readManifest(e.Name())
		if !ok {
			continue
		}
		th, by := m.dirStats(e.Name())
		out = append(out, Info{NodeID: mf.NodeID, Name: mf.NodeName, SyncedAt: m.syncedAt(e.Name(), mf), DataThrough: th, Bytes: by, Version: mf.Version, Targets: mf.Targets})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (m *Manager) syncedAt(id string, mf Manifest) int64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	if st := m.status[id]; st != nil && st.LastOKAt > 0 {
		return st.LastOKAt
	}
	return mf.Now
}

// Has reports whether a replica of id exists here.
func (m *Manager) Has(id string) bool {
	if !ValidNodeID(id) {
		return false
	}
	_, ok := m.readManifest(id)
	return ok
}

// Store gives read access to a replica's rollups through the normal series/summary code.
func (m *Manager) Store(id string) *store.Store {
	m.mu.Lock()
	defer m.mu.Unlock()
	s := m.stores[id]
	if s == nil {
		s = store.New(m.repDir(id))
		m.stores[id] = s
	}
	return s
}

// ManifestOf returns the stored manifest with a file list computed from the local copy.
func (m *Manager) ManifestOf(id string) (Manifest, bool) {
	mf, ok := m.readManifest(id)
	if !ok {
		return mf, false
	}
	mf.Files = rollupFiles(m.repDir(id))
	mf.Now = m.syncedAt(id, mf)
	if n := len(mf.Files); n > 0 {
		mf.DataThrough = tailT(filepath.Join(m.repDir(id), mf.Files[n-1].Name))
	}
	return mf, true
}

// Incidents loads the stored incident list of a replica (newest first, filtered like /v1/incidents).
func (m *Manager) Incidents(id string, since int64, limit int) []store.Incident {
	var all []store.Incident
	if data, err := os.ReadFile(filepath.Join(m.repDir(id), "incidents.json")); err == nil {
		json.Unmarshal(data, &all)
	}
	out := make([]store.Incident, 0)
	for _, inc := range all {
		if inc.EndedAt != nil && *inc.EndedAt < since {
			continue
		}
		out = append(out, inc)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].StartedAt > out[j].StartedAt })
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}

// DownSeconds mirrors Engine.DownSeconds for a replica's incidents.
func (m *Manager) DownSeconds(id string, now int64) func(target string, from, to int64) float64 {
	incs := m.Incidents(id, 0, MaxIncidents)
	return func(target string, from, to int64) float64 {
		total := 0.0
		for _, inc := range incs {
			if inc.TargetID != target || inc.Kind != "down" {
				continue
			}
			s, e := inc.StartedAt, now
			if inc.EndedAt != nil {
				e = *inc.EndedAt
			}
			if s < from {
				s = from
			}
			if e > to {
				e = to
			}
			if e > s {
				total += float64(e - s)
			}
		}
		return total
	}
}

// ---- origin side: serving our own history to peers / the app ----

// rollupFiles lists rollup-YYYYMMDD.jsonl files in dir, oldest first.
func rollupFiles(dir string) []FileInfo {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []FileInfo
	for _, e := range entries {
		if e.IsDir() || !fileRe.MatchString(e.Name()) {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		fi := FileInfo{Name: e.Name(), Size: info.Size()}
		if info.Size() >= headBytes {
			fi.Head = headHash(filepath.Join(dir, e.Name()))
		}
		out = append(out, fi)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func headHash(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	buf := make([]byte, headBytes)
	if _, err := io.ReadFull(f, buf); err != nil {
		return ""
	}
	h := sha256.Sum256(buf)
	return hex.EncodeToString(h[:])
}

// OriginManifest describes the rollup files in dir (the live state dir).
func OriginManifest(dir, nodeID, nodeName, version string, days int, targets []config.Target, now int64) Manifest {
	mf := Manifest{Service: "internetmonitor-agent", NodeID: nodeID, NodeName: nodeName, Version: version, Now: now,
		RetentionRollupDays: days, Targets: targets, Files: rollupFiles(dir)}
	if n := len(mf.Files); n > 0 {
		mf.DataThrough = tailT(filepath.Join(dir, mf.Files[n-1].Name))
	}
	return mf
}

// ServeFile writes complete lines of a rollup file from ?offset (at most ChunkBytes).
// Headers: X-Replica-Size = file size, X-Replica-Next = offset after the returned bytes.
func ServeFile(w http.ResponseWriter, r *http.Request, dir string) {
	name := r.URL.Query().Get("name")
	if !fileRe.MatchString(name) {
		http.Error(w, `{"error":"bad file name"}`, http.StatusBadRequest)
		return
	}
	off, err := strconv.ParseInt(r.URL.Query().Get("offset"), 10, 64)
	if r.URL.Query().Get("offset") == "" {
		off, err = 0, nil
	}
	if err != nil || off < 0 {
		http.Error(w, `{"error":"bad offset"}`, http.StatusBadRequest)
		return
	}
	f, err := os.Open(filepath.Join(dir, name))
	if err != nil {
		http.Error(w, `{"error":"not found"}`, http.StatusNotFound)
		return
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		http.Error(w, `{"error":"stat failed"}`, http.StatusInternalServerError)
		return
	}
	size := st.Size()
	w.Header().Set("X-Replica-Size", strconv.FormatInt(size, 10))
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	if off > size {
		http.Error(w, `{"error":"offset beyond end"}`, http.StatusConflict)
		return
	}
	n := size - off
	if n > ChunkBytes {
		n = ChunkBytes
	}
	buf := make([]byte, n)
	if n > 0 {
		if _, err := f.ReadAt(buf, off); err != nil && !errors.Is(err, io.EOF) {
			http.Error(w, `{"error":"read failed"}`, http.StatusInternalServerError)
			return
		}
	}
	if i := bytes.LastIndexByte(buf, '\n'); i >= 0 {
		buf = buf[:i+1]
	} else {
		buf = buf[:0]
	}
	w.Header().Set("X-Replica-Next", strconv.FormatInt(off+int64(len(buf)), 10))
	if strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") && len(buf) > 512 {
		w.Header().Set("Content-Encoding", "gzip")
		gz := gzip.NewWriter(w)
		gz.Write(buf)
		gz.Close()
		return
	}
	w.Write(buf)
}

// tailT returns the "t" of the last complete line of a rollup file (0 if unknown).
func tailT(path string) int64 {
	f, err := os.Open(path)
	if err != nil {
		return 0
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || st.Size() == 0 {
		return 0
	}
	n := int64(1024)
	if st.Size() < n {
		n = st.Size()
	}
	buf := make([]byte, n)
	if _, err := f.ReadAt(buf, st.Size()-n); err != nil && !errors.Is(err, io.EOF) {
		return 0
	}
	buf = bytes.TrimRight(buf, "\n")
	if i := bytes.LastIndexByte(buf, '\n'); i >= 0 {
		buf = buf[i+1:]
	}
	var rec struct {
		T int64 `json:"t"`
	}
	if json.Unmarshal(buf, &rec) != nil {
		return 0
	}
	return rec.T
}

// ---- peer side: pulling ----

func (m *Manager) get(ctx context.Context, p Peer, path string, q url.Values) (*http.Response, error) {
	u := url.URL{Scheme: "http", Host: net.JoinHostPort(p.Host, strconv.Itoa(p.Port)), Path: path, RawQuery: q.Encode()}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+p.Token)
	resp, err := m.client.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode/100 != 2 {
		defer resp.Body.Close()
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		msg := strings.TrimSpace(string(b))
		var e struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(b, &e) == nil && e.Error != "" {
			msg = e.Error
		}
		return nil, fmt.Errorf("%s %s: HTTP %d %s", p.Host, path, resp.StatusCode, msg)
	}
	return resp, nil
}

func (m *Manager) syncPeer(ctx context.Context, p Peer) error {
	resp, err := m.get(ctx, p, "/v1/replica/manifest", nil)
	if err != nil {
		return err
	}
	var mf Manifest
	err = json.NewDecoder(io.LimitReader(resp.Body, 8<<20)).Decode(&mf)
	resp.Body.Close()
	if err != nil {
		return fmt.Errorf("manifest: %w", err)
	}
	if mf.Service != "internetmonitor-agent" || mf.NodeID != p.NodeID {
		return fmt.Errorf("peer identity mismatch (got %q)", mf.NodeID)
	}
	dir := m.repDir(p.NodeID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	cutoff := m.now().Add(-time.Duration(m.retention()+1) * 24 * time.Hour).UTC().Format("20060102")
	var total int64
	for _, fi := range mf.Files {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		day := strings.TrimSuffix(strings.TrimPrefix(fi.Name, "rollup-"), ".jsonl")
		if day <= cutoff || !fileRe.MatchString(fi.Name) { // <=: Prune deletes the cutoff day too
			continue
		}
		path := filepath.Join(dir, fi.Name)
		local := fileSize(path)
		// Peer reset its history, or rewrote the file: drop ours and refetch from 0.
		if local > fi.Size || (local >= headBytes && fi.Head != "" && headHash(path) != fi.Head) {
			os.Remove(path)
			local = 0
		}
		if total += local; total > MaxReplicaBytes {
			return fmt.Errorf("replica of %s exceeds %d MB; not growing it further", p.Name, MaxReplicaBytes>>20)
		}
		if local < fi.Size {
			if err := m.fetchFile(ctx, p, fi.Name, path, local); err != nil {
				return err
			}
		}
	}
	// incidents: full list each round (small), replaced atomically
	q := url.Values{"since": {"0"}, "limit": {strconv.Itoa(MaxIncidents)}}
	ir, err := m.get(ctx, p, "/v1/incidents", q)
	if err != nil {
		return err
	}
	data, err := io.ReadAll(io.LimitReader(ir.Body, 16<<20))
	ir.Body.Close()
	if err != nil {
		return err
	}
	var check []store.Incident
	if json.Unmarshal(data, &check) != nil {
		return errors.New("incidents: invalid JSON")
	}
	if err := config.WriteFileAtomic(filepath.Join(dir, "incidents.json"), data, 0o600); err != nil {
		return err
	}
	mf.Files = nil // computed locally when served
	mf.Now = m.now().Unix()
	mfData, _ := json.Marshal(mf)
	if err := config.WriteFileAtomic(filepath.Join(dir, "manifest.json"), mfData, 0o600); err != nil {
		return err
	}
	// keep the copy within retention
	m.Store(p.NodeID).Prune(m.now().Unix(), 0, m.retention())
	if p.Name != mf.NodeName && mf.NodeName != "" {
		m.mu.Lock()
		for i := range m.peers {
			if m.peers[i].NodeID == p.NodeID {
				m.peers[i].Name = mf.NodeName
			}
		}
		m.savePeersLocked()
		m.mu.Unlock()
	}
	return nil
}

func fileSize(path string) int64 {
	if st, err := os.Stat(path); err == nil {
		return st.Size()
	}
	return 0
}

func (m *Manager) fetchFile(ctx context.Context, p Peer, name, path string, off int64) error {
	for guard := 0; guard < 4096; guard++ {
		resp, err := m.get(ctx, p, "/v1/replica/file", url.Values{"name": {name}, "offset": {strconv.FormatInt(off, 10)}})
		if err != nil {
			return err
		}
		next, _ := strconv.ParseInt(resp.Header.Get("X-Replica-Next"), 10, 64)
		size, _ := strconv.ParseInt(resp.Header.Get("X-Replica-Size"), 10, 64)
		f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			resp.Body.Close()
			return err
		}
		n, err := io.Copy(f, io.LimitReader(resp.Body, ChunkBytes+1))
		resp.Body.Close()
		f.Close()
		if err != nil {
			return err
		}
		if n != next-off { // truncated transfer: roll the file back to the last good offset
			os.Truncate(path, off)
			return fmt.Errorf("short read for %s at %d (%d of %d bytes)", name, off, n, next-off)
		}
		if next <= off || next >= size {
			return nil
		}
		off = next
	}
	return errors.New("too many chunks")
}

// Dir is the directory holding the copy of node id.
func (m *Manager) Dir(id string) string { return m.repDir(id) }

// RetentionDays is the local rollup retention used for summaries and pruning.
func (m *Manager) RetentionDays() int { return m.retention() }

// SeriesQuery builds a rollup-only query for a replica (a copy never holds raw samples).
func SeriesQuery(ids []string, from, to int64, points int, now int64) store.SeriesQuery {
	return store.SeriesQuery{
		IDs: ids, From: from, To: to, Points: points,
		IntervalMs:        func(string) int { return 2000 },
		RawRetentionHours: 0,
		Now:               now,
	}
}
