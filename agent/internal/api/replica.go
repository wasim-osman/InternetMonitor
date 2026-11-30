package api

import (
	"net/http"

	"imonitord/internal/replica"
)

// mountReplica registers the replication endpoints (see docs/API.md "Replication").
func (a *App) mountReplica(mux *http.ServeMux) {
	// origin: our own history, readable with a full or a read-only history token
	mux.Handle("/v1/replica/manifest", methods{"GET": a.authHistory(a.handleReplicaManifest)})
	mux.Handle("/v1/replica/file", methods{"GET": a.authHistory(a.handleReplicaFile)})
	mux.Handle("/v1/replica/token", methods{"POST": a.auth(a.handleReplicaToken)})
	// peers this node pulls from (full token only)
	mux.Handle("/v1/peers", methods{"GET": a.auth(a.handlePeers)})
	mux.Handle("/v1/peers/sync", methods{"POST": a.auth(a.handlePeersSync)})
	mux.Handle("/v1/peers/{id}", methods{"PUT": a.auth(a.handlePutPeer), "DELETE": a.auth(a.handleDeletePeer)})
	// copies held here
	mux.Handle("/v1/replicas", methods{"GET": a.auth(a.handleReplicas)})
	mux.Handle("/v1/replicas/{id}/manifest", methods{"GET": a.auth(a.withReplica(a.handleHeldManifest))})
	mux.Handle("/v1/replicas/{id}/file", methods{"GET": a.auth(a.withReplica(a.handleHeldFile))})
	mux.Handle("/v1/replicas/{id}/series", methods{"GET": a.auth(a.withReplica(a.handleHeldSeries))})
	mux.Handle("/v1/replicas/{id}/summary", methods{"GET": a.auth(a.withReplica(a.handleHeldSummary))})
	mux.Handle("/v1/replicas/{id}/incidents", methods{"GET": a.auth(a.withReplica(a.handleHeldIncidents))})
}

func (a *App) handleReplicaManifest(w http.ResponseWriter, r *http.Request) {
	a.Store.Flush()
	cfg := a.Engine.Config()
	writeJSON(w, 200, replica.OriginManifest(a.StateDir, a.Identity.NodeID, cfg.NodeName, a.Version, cfg.RetentionRollupDays, cfg.Targets, a.now().Unix()))
}

func (a *App) handleReplicaFile(w http.ResponseWriter, r *http.Request) {
	a.Store.Flush()
	replica.ServeFile(w, r, a.StateDir)
}

// POST /v1/replica/token {"name":"replica for X"} -> {"token":"..","nodeId":".."}; a read-only history token.
func (a *App) handleReplicaToken(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Name string `json:"name"`
	}
	if err := decodeBody(r, &body); err != nil {
		writeErr(w, 400, err.Error())
		return
	}
	if body.Name == "" {
		body.Name = "peer"
	}
	id, tok, err := a.addClient("replica: "+body.Name, ScopeHistory)
	if err != nil {
		writeErr(w, 500, err.Error())
		return
	}
	writeJSON(w, 200, map[string]string{"token": tok, "nodeId": a.Identity.NodeID, "clientId": id})
}

func (a *App) handlePeers(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, 200, a.Replica.Peers())
}

func (a *App) handlePeersSync(w http.ResponseWriter, r *http.Request) {
	a.Replica.Kick()
	writeJSON(w, 202, map[string]bool{"started": true})
}

func (a *App) handlePutPeer(w http.ResponseWriter, r *http.Request) {
	var p replica.Peer
	if err := decodeBody(r, &p); err != nil {
		writeErr(w, 400, err.Error())
		return
	}
	p.NodeID = r.PathValue("id")
	if err := a.Replica.SetPeer(p); err != nil {
		writeErr(w, 400, err.Error())
		return
	}
	writeJSON(w, 200, a.Replica.Peers())
}

func (a *App) handleDeletePeer(w http.ResponseWriter, r *http.Request) {
	purge := r.URL.Query().Get("purge") != "false"
	if _, err := a.Replica.RemovePeer(r.PathValue("id"), purge); err != nil {
		writeErr(w, 400, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *App) handleReplicas(w http.ResponseWriter, r *http.Request) {
	list := a.Replica.Replicas()
	if list == nil {
		list = []replica.Info{}
	}
	writeJSON(w, 200, list)
}

// withReplica 404s unless a copy of {id} is held here.
func (a *App) withReplica(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !a.Replica.Has(r.PathValue("id")) {
			writeErr(w, 404, "no replica of that node held here")
			return
		}
		h(w, r)
	}
}

func (a *App) handleHeldManifest(w http.ResponseWriter, r *http.Request) {
	mf, _ := a.Replica.ManifestOf(r.PathValue("id"))
	writeJSON(w, 200, mf)
}

func (a *App) handleHeldFile(w http.ResponseWriter, r *http.Request) {
	replica.ServeFile(w, r, a.Replica.Dir(r.PathValue("id")))
}

func (a *App) handleHeldSeries(w http.ResponseWriter, r *http.Request) {
	p, err := a.parseSeriesParams(r)
	if err != nil {
		writeErr(w, 400, err.Error())
		return
	}
	id := r.PathValue("id")
	series := a.Replica.Store(id).Series(replica.SeriesQuery(p.ids, p.from, p.to, int(p.points), a.now().Unix()))
	writeJSON(w, 200, map[string]any{"from": p.from, "to": p.to, "series": series, "replica": a.replicaMeta(id)})
}

func (a *App) handleHeldSummary(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	ids := splitIDs(r.URL.Query().Get("target"))
	if len(ids) == 0 {
		if mf, ok := a.Replica.ManifestOf(id); ok {
			for _, t := range mf.Targets {
				ids = append(ids, t.ID)
			}
		}
	}
	now := a.now().Unix()
	days := a.Replica.RetentionDays()
	res := a.Replica.Store(id).Summary(ids, now, days, a.Replica.DownSeconds(id, now))
	writeJSON(w, 200, map[string]any{"summaries": res, "replica": a.replicaMeta(id)})
}

func (a *App) handleHeldIncidents(w http.ResponseWriter, r *http.Request) {
	now := a.now().Unix()
	since, err := qInt(r, "since", now-7*86400)
	if err != nil {
		writeErr(w, 400, err.Error())
		return
	}
	limit, err := qInt(r, "limit", 200)
	if err != nil {
		writeErr(w, 400, err.Error())
		return
	}
	if limit < 1 {
		limit = 1
	}
	if limit > replica.MaxIncidents {
		limit = replica.MaxIncidents
	}
	writeJSON(w, 200, a.Replica.Incidents(r.PathValue("id"), since, int(limit)))
}

func (a *App) replicaMeta(id string) map[string]any {
	mf, _ := a.Replica.ManifestOf(id)
	return map[string]any{"nodeId": id, "nodeName": mf.NodeName, "syncedAt": mf.Now, "dataThrough": mf.DataThrough}
}
