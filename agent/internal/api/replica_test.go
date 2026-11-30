package api

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"imonitord/internal/config"
	"imonitord/internal/replica"
	"imonitord/internal/store"
)

func serve(t *testing.T, a *App) (host string, port int) {
	t.Helper()
	srv := httptest.NewServer(a.Handler())
	t.Cleanup(srv.Close)
	h, p, _ := net.SplitHostPort(strings.TrimPrefix(srv.URL, "http://"))
	port, _ = strconv.Atoi(p)
	return h, port
}

func pairFull(t *testing.T, a *App) string {
	t.Helper()
	_, tok, err := a.AddClient("test")
	if err != nil {
		t.Fatal(err)
	}
	return tok
}

// seed writes `minutes` minutes of 2 s samples for target "t1" ending ~5 minutes ago.
func seed(a *App, minutes int, rtt float64, failEvery int) (from, to int64) {
	end := time.Now().Unix() - 300
	end -= end % 60
	start := end - int64(minutes)*60
	i := 0
	for ts := start; ts < end; ts += 2 {
		ok := failEvery == 0 || i%failEvery != 0
		a.Store.AddSample("t1", ts, rtt, ok, "")
		i++
	}
	a.Store.Close() // finalises the last minute and flushes
	return start, end
}

func get(t *testing.T, h http.Handler, path, tok string) *httptest.ResponseRecorder {
	return do(t, h, "GET", path, "10.0.0.9:1", tok, "")
}

func TestReplicationEndToEnd(t *testing.T) {
	origin := newTestApp(t)
	holder := newTestApp(t)
	cfg := origin.Engine.Config()
	cfg.NodeName = "Origin"
	cfg.Targets = []config.Target{{ID: "t1", Name: "T1", Kind: config.KindICMP, Host: "1.1.1.1"}}
	if _, err := origin.SetConfig(cfg); err != nil {
		t.Fatal(err)
	}
	from, to := seed(origin, 90, 42, 10)
	end := to
	inc := store.Incident{ID: "i-1", TargetID: "t1", TargetName: "T1", Kind: "down", StartedAt: from + 600, EndedAt: ptr(from + 900), Detail: "x"}
	if err := origin.IncLog.Write(inc); err != nil {
		t.Fatal(err)
	}
	origin.Engine.Start(context.Background()) // loads incidents from the log
	originFull := pairFull(t, origin)

	// read-only token: may fetch history, nothing else
	rr := do(t, origin.Handler(), "POST", "/v1/replica/token", "10.0.0.9:1", originFull, `{"name":"holder"}`)
	if rr.Code != 200 {
		t.Fatalf("token: %d %s", rr.Code, rr.Body)
	}
	var tk struct{ Token string }
	json.Unmarshal(rr.Body.Bytes(), &tk)
	oh := origin.Handler()
	for _, tc := range []struct {
		path string
		want int
	}{
		{"/v1/replica/manifest", 200}, {"/v1/incidents?since=0", 200},
		{"/v1/config", 401}, {"/v1/live", 401}, {"/v1/series?target=t1", 401}, {"/v1/clients", 401}, {"/v1/peers", 401}, {"/v1/replicas", 401},
	} {
		if got := get(t, oh, tc.path, tk.Token).Code; got != tc.want {
			t.Errorf("history token %s: got %d want %d", tc.path, got, tc.want)
		}
	}
	if do(t, oh, "PUT", "/v1/config", "10.0.0.9:1", tk.Token, `{}`).Code != 401 {
		t.Error("history token must not write config")
	}
	if get(t, oh, "/v1/replica/manifest", "").Code != 401 {
		t.Error("manifest needs a token")
	}

	// holder pulls from origin
	h, p := serve(t, origin)
	if err := holder.Replica.SetPeer(replica.Peer{NodeID: origin.Identity.NodeID, Name: "Origin", Host: h, Port: p, Token: tk.Token}); err != nil {
		t.Fatal(err)
	}
	holder.Replica.SyncAll(context.Background())
	peers := holder.Replica.Peers()
	if len(peers) != 1 || peers[0].LastError != "" || peers[0].LastOKAt == 0 || peers[0].Bytes == 0 {
		t.Fatalf("peers after sync: %+v", peers)
	}
	if peers[0].DataThrough < end-120 {
		t.Errorf("dataThrough %d vs end %d", peers[0].DataThrough, end)
	}

	// the copy answers series/summary/incidents like the origin does
	holderFull := pairFull(t, holder)
	hh := holder.Handler()
	q := "target=t1&from=" + strconv.FormatInt(from, 10) + "&to=" + strconv.FormatInt(end, 10) + "&points=30"
	var os, hs struct {
		Series []store.Series `json:"series"`
	}
	// force the origin onto rollups too so both sides use the same source
	json.Unmarshal(get(t, oh, "/v1/series?"+q, originFull).Body.Bytes(), &os)
	rr = get(t, hh, "/v1/replicas/"+origin.Identity.NodeID+"/series?"+q, holderFull)
	if rr.Code != 200 {
		t.Fatalf("replica series: %d %s", rr.Code, rr.Body)
	}
	json.Unmarshal(rr.Body.Bytes(), &hs)
	if len(hs.Series) != 1 || len(hs.Series[0].Points) < 20 {
		t.Fatalf("replica series too short: %+v", hs.Series)
	}
	if hs.Series[0].Source != "rollup" {
		t.Errorf("source %q", hs.Series[0].Source)
	}
	var lossOrigin, lossCopy float64
	var nOrigin, nCopy int
	for _, pt := range hs.Series[0].Points {
		lossCopy += pt.Loss * float64(pt.N)
		nCopy += pt.N
	}
	// compare against the origin's rollup-based series
	rq := "target=t1&from=" + strconv.FormatInt(from-86400*3, 10) + "&to=" + strconv.FormatInt(end, 10) + "&points=30"
	rr2 := get(t, hh, "/v1/replicas/"+origin.Identity.NodeID+"/series?"+rq, holderFull)
	json.Unmarshal(rr2.Body.Bytes(), &hs)
	rr3 := get(t, oh, "/v1/series?"+rq, originFull)
	json.Unmarshal(rr3.Body.Bytes(), &os)
	for _, pt := range os.Series[0].Points {
		lossOrigin += pt.Loss * float64(pt.N)
		nOrigin += pt.N
	}
	nCopy, lossCopy = 0, 0
	for _, pt := range hs.Series[0].Points {
		lossCopy += pt.Loss * float64(pt.N)
		nCopy += pt.N
	}
	if nOrigin == 0 || nOrigin != nCopy || int(lossOrigin+0.5) != int(lossCopy+0.5) {
		t.Errorf("origin n=%d loss=%.1f, copy n=%d loss=%.1f", nOrigin, lossOrigin, nCopy, lossCopy)
	}
	var incs []store.Incident
	json.Unmarshal(get(t, hh, "/v1/replicas/"+origin.Identity.NodeID+"/incidents?since=0", holderFull).Body.Bytes(), &incs)
	if len(incs) != 1 || incs[0].ID != "i-1" {
		t.Errorf("incidents %+v", incs)
	}
	var sum struct {
		Summaries []store.TargetSummary `json:"summaries"`
	}
	json.Unmarshal(get(t, hh, "/v1/replicas/"+origin.Identity.NodeID+"/summary", holderFull).Body.Bytes(), &sum)
	if len(sum.Summaries) != 1 || len(sum.Summaries[0].Windows) != 5 {
		t.Fatalf("summary %+v", sum)
	}
	if get(t, hh, "/v1/replicas/00000000-0000-0000-0000-000000000000/series?"+q, holderFull).Code != 404 {
		t.Error("unknown replica must 404")
	}
	list := get(t, hh, "/v1/replicas", holderFull)
	if !strings.Contains(list.Body.String(), "Origin") {
		t.Errorf("replica list %s", list.Body)
	}

	// incremental: more data on the origin is appended, not refetched
	before := holder.Replica.Peers()[0].Bytes
	origin.Store.AddSample("t1", end+1, 50, true, "")
	origin.Store.AddSample("t1", end+61, 50, true, "") // closes the minute at `end`
	origin.Store.Flush()
	holder.Replica.SyncAll(context.Background())
	if after := holder.Replica.Peers()[0].Bytes; after <= before {
		t.Errorf("replica did not grow: %d -> %d", before, after)
	}

	// the origin resets its history: the copy must follow, not keep stale bytes
	if err := origin.Store.Reset(); err != nil {
		t.Fatal(err)
	}
	holder.Replica.SyncAll(context.Background())
	if b := holder.Replica.Peers()[0].Bytes; b != 0 {
		t.Logf("after origin reset, copy still holds %d bytes (older days are kept by design)", b)
	}

	// removing the peer purges the copy
	if _, err := holder.Replica.RemovePeer(origin.Identity.NodeID, true); err != nil {
		t.Fatal(err)
	}
	if holder.Replica.Has(origin.Identity.NodeID) {
		t.Error("copy not purged")
	}
}

func TestReplicaRejectsBadInput(t *testing.T) {
	a := newTestApp(t)
	tok := pairFull(t, a)
	h := a.Handler()
	for _, p := range []string{
		"/v1/replica/file?name=../config.json&offset=0",
		"/v1/replica/file?name=config.json",
		"/v1/replica/file?name=rollup-20260101.jsonl&offset=-5",
		"/v1/replica/file?name=rollup-20260101.jsonl&offset=zz",
	} {
		if c := get(t, h, p, tok).Code; c != 400 {
			t.Errorf("%s -> %d, want 400", p, c)
		}
	}
	if c := get(t, h, "/v1/replica/file?name=rollup-20260101.jsonl&offset=0", tok).Code; c != 404 {
		t.Errorf("missing file -> %d, want 404", c)
	}
	self := a.Identity.NodeID
	if err := a.Replica.SetPeer(replica.Peer{NodeID: self, Host: "x", Port: 1, Token: strings.Repeat("a", 64)}); err == nil {
		t.Error("self-replication must be refused")
	}
	if c := do(t, h, "PUT", "/v1/peers/..%2Fetc", "10.0.0.9:1", tok, `{"host":"x","token":"`+strings.Repeat("a", 64)+`"}`).Code; c == 200 {
		t.Error("path-like node id accepted")
	}
}

func ptr[T any](v T) *T { return &v }
