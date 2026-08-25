// ===========================================================================
// Admin Dashboard — application logic
// ===========================================================================

let state = {
  session: null,
  adminProfile: null,
  selectedElectionId: null,
  elections: [],
  positions: [],
  candidates: [],
};

function escapeHtml(str) {
  const div = document.createElement("div");
  div.textContent = str ?? "";
  return div.innerHTML;
}

function toast(message, type = "") {
  const el = document.getElementById("toast");
  el.textContent = message;
  el.className = "toast " + type;
  el.style.display = "block";
  clearTimeout(el._timer);
  el._timer = setTimeout(() => { el.style.display = "none"; }, 3800);
}

// ---------------------------------------------------------------------------
// Auth
// ---------------------------------------------------------------------------

document.getElementById("loginBtn").addEventListener("click", login);

async function login() {
  const email = document.getElementById("loginEmail").value.trim();
  const password = document.getElementById("loginPassword").value;
  const errEl = document.getElementById("loginError");
  errEl.style.display = "none";

  const { data, error } = await supabaseClient.auth.signInWithPassword({ email, password });
  if (error) {
    errEl.textContent = error.message;
    errEl.style.display = "block";
    return;
  }

  state.session = data.session;

  const { data: profile, error: profileError } = await supabaseClient
    .from("admin_profiles")
    .select("*")
    .eq("id", data.user.id)
    .single();

  if (profileError || !profile || !profile.is_active) {
    errEl.textContent = "This account is not an active administrator.";
    errEl.style.display = "block";
    await supabaseClient.auth.signOut();
    return;
  }

  state.adminProfile = profile;
  enterApp();
}

document.getElementById("logoutBtn").addEventListener("click", async () => {
  await supabaseClient.auth.signOut();
  location.reload();
});

async function enterApp() {
  document.getElementById("loginScreen").style.display = "none";
  document.getElementById("appShell").style.display = "flex";
  document.getElementById("adminNameTag").textContent = state.adminProfile.full_name + " · " + state.adminProfile.role;

  await loadElections();
  await switchView("dashboard");
}

// ---------------------------------------------------------------------------
// Navigation
// ---------------------------------------------------------------------------

document.querySelectorAll(".nav-item").forEach(item => {
  item.addEventListener("click", () => switchView(item.dataset.view));
});

async function switchView(name) {
  document.querySelectorAll(".nav-item").forEach(n => n.classList.toggle("active", n.dataset.view === name));
  document.querySelectorAll(".view").forEach(v => v.classList.toggle("active", v.id === `view-${name}`));

  if (name === "dashboard") await renderDashboard();
  if (name === "elections") renderElectionsTable();
  if (name === "students") await renderStudents();
  if (name === "positions") await renderPositions();
  if (name === "candidates") await renderCandidatesView();
  if (name === "results") await renderResultsView();
  if (name === "audit") await renderAudit();
}

// ---------------------------------------------------------------------------
// Elections
// ---------------------------------------------------------------------------

async function loadElections() {
  const { data, error } = await supabaseClient.from("elections").select("*").order("created_at", { ascending: false });
  if (error) { toast("Failed to load elections: " + error.message, "error"); return; }
  state.elections = data || [];
  if (!state.selectedElectionId && state.elections.length > 0) {
    state.selectedElectionId = state.elections[0].id;
  }
}

function statusBadge(status) {
  const cls = { DRAFT: "draft", READY: "ready", VOTING_OPEN: "open", VOTING_CLOSED: "closed", RESULTS_PUBLISHED: "published" }[status] || "draft";
  return `<span class="badge ${cls}">${status.replace("_", " ")}</span>`;
}

function renderElectionsTable() {
  const body = document.getElementById("electionsTableBody");
  body.innerHTML = state.elections.map(e => `
    <tr>
      <td>${escapeHtml(e.name)}</td>
      <td>${statusBadge(e.status)}</td>
      <td>${escapeHtml(e.academic_year || "—")}</td>
      <td>
        ${e.id === state.selectedElectionId
          ? '<span class="small-muted">Selected</span>'
          : `<button class="secondary" data-select-election="${e.id}">Select</button>`}
      </td>
    </tr>`).join("") || `<tr><td colspan="4" class="small-muted">No elections yet.</td></tr>`;

  body.querySelectorAll("[data-select-election]").forEach(btn => {
    btn.addEventListener("click", () => {
      state.selectedElectionId = btn.dataset.selectElection;
      renderElectionsTable();
      toast("Election selected");
    });
  });
}

document.getElementById("createElectionBtn").addEventListener("click", async () => {
  const name = document.getElementById("newElectionName").value.trim();
  const year = document.getElementById("newElectionYear").value.trim();
  if (!name) { toast("Election name is required.", "error"); return; }

  const { data, error } = await supabaseClient.from("elections")
    .insert({ name, academic_year: year || null, status: "DRAFT" })
    .select().single();

  if (error) { toast("Failed to create election: " + error.message, "error"); return; }

  toast("Election created", "success");
  document.getElementById("newElectionName").value = "";
  document.getElementById("newElectionYear").value = "";
  await loadElections();
  state.selectedElectionId = data.id;
  renderElectionsTable();
});

document.getElementById("resetVotesBtn").addEventListener("click", async () => {
  const election = currentElection();
  if (!election) { toast("Select an election first.", "error"); return; }
  if (!confirm(`Reset all votes for "${election.name}"? This deletes every ballot and voting session for this election and cannot be undone.`)) return;

  const { data, error } = await supabaseClient.rpc("admin_reset_votes", { p_election_id: election.id });
  if (error || !data.ok) { toast("Reset failed: " + (data?.error || error?.message), "error"); return; }

  document.getElementById("resetVotesResult").textContent =
    `Deleted ${data.ballots_deleted} ballot(s), ${data.participation_deleted} participation record(s), ${data.sessions_deleted} session(s).`;
  toast("Votes reset for this election", "success");
});

function currentElection() {
  return state.elections.find(e => e.id === state.selectedElectionId) || null;
}

// ---------------------------------------------------------------------------
// Dashboard
// ---------------------------------------------------------------------------

async function renderDashboard() {
  await loadElections();
  const election = currentElection();
  document.getElementById("dashElectionName").textContent = election
    ? `${election.name} — ${election.status.replace("_", " ")}`
    : "No election selected. Create one under Elections.";

  const metricGrid = document.getElementById("metricGrid");
  const lifecyclePanel = document.getElementById("lifecyclePanel");

  if (!election) {
    metricGrid.innerHTML = "";
    lifecyclePanel.innerHTML = `<p class="small-muted">Create and select an election to get started.</p>`;
    return;
  }

  const { data: turnout } = await supabaseClient.rpc("admin_get_turnout", { p_election_id: election.id });
  const { count: positionsCount } = await supabaseClient.from("positions").select("id", { count: "exact", head: true }).eq("election_id", election.id);
  const { count: candidatesCount } = await supabaseClient.from("candidates").select("id", { count: "exact", head: true }).eq("election_id", election.id);

  metricGrid.innerHTML = `
    <div class="metric-card"><div class="m-label">Total students</div><div class="m-value">${turnout?.total_eligible ?? "—"}</div></div>
    <div class="metric-card"><div class="m-label">Voted</div><div class="m-value">${turnout?.voted ?? "—"}</div></div>
    <div class="metric-card"><div class="m-label">Turnout</div><div class="m-value">${turnout ? turnout.turnout_pct + "%" : "—"}</div></div>
    <div class="metric-card"><div class="m-label">Positions / Candidates</div><div class="m-value" style="font-size:22px;">${positionsCount ?? 0} / ${candidatesCount ?? 0}</div></div>
  `;

  lifecyclePanel.innerHTML = renderLifecycleControls(election);
  wireLifecycleButtons(election);
}

function renderLifecycleControls(election) {
  const steps = ["DRAFT", "READY", "VOTING_OPEN", "VOTING_CLOSED", "RESULTS_PUBLISHED", "CLOSED"];
  const currentIdx = steps.indexOf(election.status);
  const stepsHtml = steps.map((s, i) => `<span class="badge ${i <= currentIdx ? statusClass(s) : 'draft'}" style="opacity:${i<=currentIdx?1:0.4}">${s.replace('_',' ')}</span>`).join(' &rarr; ');

  let actionHtml = "";
  if (election.status === "DRAFT") {
    actionHtml = `<button id="markReadyBtn">Mark ready</button>`;
  } else if (election.status === "READY") {
    actionHtml = `
      <button id="startElectionBtn" class="success">Start election (open voting)</button>
      <button id="revertDraftBtn" class="secondary">Back to draft</button>`;
  } else if (election.status === "VOTING_OPEN") {
    actionHtml = `<button id="endElectionBtn" class="danger">End voting</button>`;
  } else if (election.status === "VOTING_CLOSED") {
    actionHtml = `
      <button id="reopenElectionBtn" class="secondary">Reopen voting</button>
      <button id="publishResultsBtn" class="success">Publish results</button>`;
  } else if (election.status === "RESULTS_PUBLISHED") {
    actionHtml = `
      <span class="small-muted" style="display:block;margin-bottom:10px;">Results published${election.results_published_at ? " on " + new Date(election.results_published_at).toLocaleString() : ""}.</span>
      <button id="unpublishResultsBtn" class="secondary">Unpublish results</button>
      <button id="closeElectionBtn" class="danger">Close election</button>`;
  } else if (election.status === "CLOSED") {
    actionHtml = `<span class="small-muted">This election is closed and archived. No further changes can be made.</span>`;
  }

  return `<h3>Election lifecycle</h3><div class="lifecycle-steps">${stepsHtml}</div><div class="lifecycle-actions">${actionHtml}</div>`;
}

function statusClass(status) {
  return { DRAFT: "draft", READY: "ready", VOTING_OPEN: "open", VOTING_CLOSED: "closed", RESULTS_PUBLISHED: "published", CLOSED: "draft" }[status];
}

async function callLifecycleRpc(rpcName, electionId, successMessage, failMessage) {
  const { data, error } = await supabaseClient.rpc(rpcName, { p_election_id: electionId });
  if (error || !data.ok) {
    toast(failMessage || ("Failed: " + (data?.error || error?.message)), "error");
    return false;
  }
  toast(successMessage, "success");
  return true;
}

function wireLifecycleButtons(election) {
  document.getElementById("markReadyBtn")?.addEventListener("click", async () => {
    if (await callLifecycleRpc("admin_mark_ready", election.id, "Election marked ready")) await refreshCurrentElectionAnd(renderDashboard);
  });

  document.getElementById("revertDraftBtn")?.addEventListener("click", async () => {
    if (await callLifecycleRpc("admin_revert_to_draft", election.id, "Back to draft")) await refreshCurrentElectionAnd(renderDashboard);
  });

  document.getElementById("startElectionBtn")?.addEventListener("click", async () => {
    const ok = await callLifecycleRpc("admin_start_election", election.id, "Voting is now open",
      "Not ready to start — see readiness details on Votes & Results.");
    if (ok) await refreshCurrentElectionAnd(renderDashboard);
  });

  document.getElementById("endElectionBtn")?.addEventListener("click", async () => {
    if (!confirm("End voting now? Students will no longer be able to submit ballots. You can reopen voting later if needed.")) return;
    if (await callLifecycleRpc("admin_end_election", election.id, "Voting ended")) await refreshCurrentElectionAnd(renderDashboard);
  });

  document.getElementById("reopenElectionBtn")?.addEventListener("click", async () => {
    if (!confirm("Reopen voting? Students who haven't voted yet will be able to vote again.")) return;
    if (await callLifecycleRpc("admin_reopen_election", election.id, "Voting reopened")) await refreshCurrentElectionAnd(renderDashboard);
  });

  document.getElementById("publishResultsBtn")?.addEventListener("click", async () => {
    if (!confirm("Publish final results? Students will immediately see results on the voting portal.")) return;
    if (await callLifecycleRpc("admin_publish_results", election.id, "Results published")) await refreshCurrentElectionAnd(renderDashboard);
  });

  document.getElementById("unpublishResultsBtn")?.addEventListener("click", async () => {
    if (!confirm("Unpublish results? Students will no longer see results until you publish again.")) return;
    if (await callLifecycleRpc("admin_unpublish_results", election.id, "Results unpublished")) await refreshCurrentElectionAnd(renderDashboard);
  });

  document.getElementById("closeElectionBtn")?.addEventListener("click", async () => {
    if (!confirm("Close this election permanently? This cannot be undone — no further changes will be possible.")) return;
    if (await callLifecycleRpc("admin_close_election", election.id, "Election closed")) await refreshCurrentElectionAnd(renderDashboard);
  });
}

async function refreshCurrentElectionAnd(renderFn) {
  await loadElections();
  await renderFn();
}

// ---------------------------------------------------------------------------
// Students
// ---------------------------------------------------------------------------

document.getElementById("importStudentsBtn").addEventListener("click", async () => {
  const raw = document.getElementById("csvInput").value.trim();
  if (!raw) { toast("Paste some CSV rows first.", "error"); return; }

  const lines = raw.split("\n").map(l => l.trim()).filter(Boolean);
  const rows = [];
  for (const line of lines) {
    const [indexNumber, ...rest] = line.split(",");
    const fullName = rest.join(",").trim();
    if (indexNumber && indexNumber.toLowerCase().trim() === "index_number") continue; // skip header
    if (!indexNumber || !fullName) continue;
    rows.push({ index_number: indexNumber.trim(), full_name: fullName });
  }

  if (rows.length === 0) { toast("No valid rows found.", "error"); return; }

  const { data, error } = await supabaseClient.rpc("admin_import_students", { p_rows: rows });
  if (error || !data.ok) { toast("Import failed: " + (data?.error || error?.message), "error"); return; }

  document.getElementById("importResult").textContent =
    `Inserted ${data.inserted}, updated ${data.updated}, skipped ${data.skipped.length}.`;
  toast("Import complete", "success");
  document.getElementById("csvInput").value = "";
  await renderStudents();
});

async function renderStudents() {
  const election = currentElection();
  const { data: students, error } = await supabaseClient.from("students").select("*").order("index_number");
  if (error) { toast("Failed to load students: " + error.message, "error"); return; }

  let participationByStudent = {};
  if (election) {
    const { data: participation } = await supabaseClient
      .from("voter_participation").select("student_id, has_voted").eq("election_id", election.id);
    (participation || []).forEach(p => { participationByStudent[p.student_id] = p.has_voted; });
  }

  const search = document.getElementById("studentSearch").value.trim().toLowerCase();
  const filtered = (students || []).filter(s =>
    !search || s.index_number.toLowerCase().includes(search) || s.full_name.toLowerCase().includes(search)
  );

  const body = document.getElementById("studentsTableBody");
  body.innerHTML = filtered.map(s => `
    <tr>
      <td><span style="font-family:'IBM Plex Mono',monospace;">${escapeHtml(s.index_number)}</span></td>
      <td>${escapeHtml(s.full_name)}</td>
      <td><span class="badge ${s.is_active ? 'active' : 'inactive'}">${s.is_active ? 'Active' : 'Disabled'}</span></td>
      <td>${participationByStudent[s.id] ? '&#10003; Voted' : '—'}</td>
      <td><button class="secondary" data-toggle-student="${s.id}" data-active="${s.is_active}">${s.is_active ? 'Disable' : 'Enable'}</button></td>
    </tr>`).join("") || `<tr><td colspan="5" class="small-muted">No students found.</td></tr>`;

  body.querySelectorAll("[data-toggle-student]").forEach(btn => {
    btn.addEventListener("click", async () => {
      const id = btn.dataset.toggleStudent;
      const currentlyActive = btn.dataset.active === "true";
      const { data, error } = await supabaseClient.rpc("admin_set_student_active", {
        p_student_id: id, p_is_active: !currentlyActive,
      });
      if (error || !data.ok) { toast("Failed to update student.", "error"); return; }
      toast(currentlyActive ? "Student disabled" : "Student enabled", "success");
      await renderStudents();
    });
  });
}

document.getElementById("studentSearch").addEventListener("input", () => renderStudents());

// ---------------------------------------------------------------------------
// Positions
// ---------------------------------------------------------------------------

async function renderPositions() {
  const election = currentElection();
  if (!election) {
    document.getElementById("positionsTableBody").innerHTML = `<tr><td colspan="5" class="small-muted">Select an election first.</td></tr>`;
    return;
  }
  const { data, error } = await supabaseClient.from("positions").select("*").eq("election_id", election.id).order("display_order");
  if (error) { toast("Failed to load positions: " + error.message, "error"); return; }
  state.positions = data || [];

  const body = document.getElementById("positionsTableBody");
  body.innerHTML = state.positions.map(p => `
    <tr>
      <td>${p.display_order}</td>
      <td>${escapeHtml(p.name)}</td>
      <td>${p.voting_type === "YES_NO" ? "YES / NO" : "Single choice"}</td>
      <td>${p.is_required ? "Yes" : "No"}</td>
      <td><button class="danger" data-delete-position="${p.id}">Delete</button></td>
    </tr>`).join("") || `<tr><td colspan="5" class="small-muted">No positions configured yet.</td></tr>`;

  body.querySelectorAll("[data-delete-position]").forEach(btn => {
    btn.addEventListener("click", async () => {
      if (!confirm("Delete this position and all its candidates?")) return;
      const { error } = await supabaseClient.from("positions").delete().eq("id", btn.dataset.deletePosition);
      if (error) { toast("Failed to delete: " + error.message, "error"); return; }
      toast("Position deleted", "success");
      await renderPositions();
    });
  });
}

document.getElementById("addPositionBtn").addEventListener("click", async () => {
  const election = currentElection();
  if (!election) { toast("Select an election first.", "error"); return; }

  const name = document.getElementById("newPositionName").value.trim();
  if (!name) { toast("Position name is required.", "error"); return; }

  const payload = {
    election_id: election.id,
    name,
    description: document.getElementById("newPositionDesc").value.trim() || null,
    voting_type: document.getElementById("newPositionType").value,
    display_order: parseInt(document.getElementById("newPositionOrder").value, 10) || 0,
    is_required: document.getElementById("newPositionRequired").checked,
  };

  const { error } = await supabaseClient.from("positions").insert(payload);
  if (error) { toast("Failed to add position: " + error.message, "error"); return; }

  toast("Position added", "success");
  ["newPositionName", "newPositionDesc", "newPositionOrder"].forEach(id => document.getElementById(id).value = "");
  await renderPositions();
});

// ---------------------------------------------------------------------------
// Candidates
// ---------------------------------------------------------------------------

async function renderCandidatesView() {
  const election = currentElection();
  if (!election) {
    document.getElementById("candidatesTableBody").innerHTML = `<tr><td colspan="5" class="small-muted">Select an election first.</td></tr>`;
    document.getElementById("newCandidatePosition").innerHTML = "";
    return;
  }

  const { data: positions } = await supabaseClient.from("positions").select("*").eq("election_id", election.id).order("display_order");
  state.positions = positions || [];
  document.getElementById("newCandidatePosition").innerHTML = state.positions
    .map(p => `<option value="${p.id}">${escapeHtml(p.name)}</option>`).join("");

  const { data: candidates, error } = await supabaseClient.from("candidates").select("*").eq("election_id", election.id).order("display_order");
  if (error) { toast("Failed to load candidates: " + error.message, "error"); return; }
  state.candidates = candidates || [];

  const positionNameById = Object.fromEntries(state.positions.map(p => [p.id, p.name]));

  const body = document.getElementById("candidatesTableBody");
  body.innerHTML = state.candidates.map(c => `
    <tr>
      <td>${c.photo_path ? `<img class="candidate-row-photo" src="${resolvePhotoUrl(c.photo_path)}" />` : `<div class="candidate-row-photo"></div>`}</td>
      <td>${escapeHtml(c.full_name)}</td>
      <td>${escapeHtml(positionNameById[c.position_id] || "—")}</td>
      <td><span class="badge ${c.is_active ? 'active' : 'inactive'}">${c.is_active ? 'Active' : 'Inactive'}</span></td>
      <td><button class="danger" data-delete-candidate="${c.id}">Delete</button></td>
    </tr>`).join("") || `<tr><td colspan="5" class="small-muted">No candidates yet.</td></tr>`;

  body.querySelectorAll("[data-delete-candidate]").forEach(btn => {
    btn.addEventListener("click", async () => {
      if (!confirm("Delete this candidate?")) return;
      const { error } = await supabaseClient.from("candidates").delete().eq("id", btn.dataset.deleteCandidate);
      if (error) { toast("Failed to delete: " + error.message, "error"); return; }
      toast("Candidate deleted", "success");
      await renderCandidatesView();
    });
  });
}

function resolvePhotoUrl(path) {
  const { data } = supabaseClient.storage.from("candidate-images").getPublicUrl(path);
  return data.publicUrl;
}

document.getElementById("addCandidateBtn").addEventListener("click", async () => {
  const election = currentElection();
  if (!election) { toast("Select an election first.", "error"); return; }

  const positionId = document.getElementById("newCandidatePosition").value;
  const name = document.getElementById("newCandidateName").value.trim();
  if (!positionId || !name) { toast("Position and name are required.", "error"); return; }

  let photoPath = null;
  const fileInput = document.getElementById("newCandidatePhoto");
  if (fileInput.files && fileInput.files[0]) {
    const file = fileInput.files[0];
    const path = `${election.id}/${crypto.randomUUID()}-${file.name}`;
    const { error: uploadError } = await supabaseClient.storage.from("candidate-images").upload(path, file);
    if (uploadError) { toast("Photo upload failed: " + uploadError.message, "error"); return; }
    photoPath = path;
  }

  const payload = {
    election_id: election.id,
    position_id: positionId,
    full_name: name,
    short_bio: document.getElementById("newCandidateBio").value.trim() || null,
    symbol: document.getElementById("newCandidateSymbol").value.trim() || null,
    photo_path: photoPath,
  };

  const { error } = await supabaseClient.from("candidates").insert(payload);
  if (error) { toast("Failed to add candidate: " + error.message, "error"); return; }

  toast("Candidate added", "success");
  ["newCandidateName", "newCandidateBio", "newCandidateSymbol"].forEach(id => document.getElementById(id).value = "");
  fileInput.value = "";
  await renderCandidatesView();
});

// ---------------------------------------------------------------------------
// Results / Readiness
// ---------------------------------------------------------------------------

async function renderResultsView() {
  const election = currentElection();
  const readinessPanel = document.getElementById("readinessPanel");
  const resultsPanel = document.getElementById("resultsPanel");

  if (!election) {
    readinessPanel.innerHTML = "";
    resultsPanel.innerHTML = `<p class="small-muted">Select an election first.</p>`;
    return;
  }

  if (election.status === "DRAFT" || election.status === "READY") {
    const { data } = await supabaseClient.rpc("admin_check_readiness", { p_election_id: election.id });
    readinessPanel.innerHTML = `<h3>Readiness check</h3>` + (data.ready
      ? `<div class="readiness-item ok">&#10003; All checks passed — ready to start voting.</div>`
      : (data.issues || []).map(i => `<div class="readiness-item fail">&#10007; ${describeIssue(i)}</div>`).join(""));
  } else {
    readinessPanel.innerHTML = "";
  }

  const { data: results, error } = await supabaseClient.rpc("admin_get_live_results", { p_election_id: election.id });
  if (error || !results.ok) {
    resultsPanel.innerHTML = `<p class="small-muted">Results not available yet.</p>`;
    return;
  }

  resultsPanel.innerHTML = `<h3>${election.status === 'VOTING_OPEN' ? 'Live results' : 'Results'}</h3>` +
    results.positions.map(renderAdminResultPosition).join("");
}

function renderAdminResultPosition(pos) {
  const isYesNo = pos.voting_type === "YES_NO";
  const total = isYesNo
    ? pos.candidates.reduce((sum, c) => sum + c.yes_votes + c.no_votes, 0)
    : pos.candidates.reduce((sum, c) => sum + c.votes, 0);

  // Compute a winner for display purposes even before publication.
  let winnerId = null;
  if (!isYesNo && pos.candidates.length > 0) {
    winnerId = pos.candidates.reduce((best, c) => (c.votes > (best?.votes ?? -1) ? c : best), null)?.candidate_id;
  }

  const rows = isYesNo
    ? adminYesNoRow(pos.candidates[0], total)
    : pos.candidates.map(c => adminCandidateRow(c, winnerId, total)).join("");

  return `
    <div class="result-position">
      <div class="rp-header">
        <span class="rp-name">${escapeHtml(pos.position_name)}</span>
        <span class="rp-total">${total} vote${total === 1 ? '' : 's'}</span>
      </div>
      ${rows}
    </div>`;
}

function adminCandidateRow(c, winnerId, total) {
  const isWinner = c.candidate_id === winnerId && total > 0;
  const pct = total > 0 ? Math.round((c.votes / total) * 100) : 0;
  const photo = c.photo_path
    ? `<img class="rc-photo" src="${resolvePhotoUrl(c.photo_path)}" />`
    : `<div class="rc-photo"></div>`;
  return `
    <div class="result-candidate ${isWinner ? 'winner' : ''}">
      ${photo}
      <div class="rc-body">
        <div class="rc-toprow">
          <span class="rc-name">${escapeHtml(c.full_name)}${isWinner ? '<span class="winner-star">&#9733;</span>' : ''}</span>
          <span class="rc-stat">${c.votes} &middot; ${pct}%</span>
        </div>
        <div class="progress-track"><div class="progress-fill" style="width:${pct}%;"></div></div>
      </div>
    </div>`;
}

function adminYesNoRow(c, total) {
  if (!c) return `<p class="small-muted">No candidate configured.</p>`;
  const yesPct = total > 0 ? Math.round((c.yes_votes / total) * 100) : 0;
  const noPct = total > 0 ? Math.round((c.no_votes / total) * 100) : 0;
  const isElected = c.yes_votes > c.no_votes && total > 0;
  const photo = c.photo_path
    ? `<img class="rc-photo" src="${resolvePhotoUrl(c.photo_path)}" />`
    : `<div class="rc-photo"></div>`;
  return `
    <div class="result-candidate ${isElected ? 'winner' : ''}">
      ${photo}
      <div class="rc-body">
        <div class="rc-toprow"><span class="rc-name">${escapeHtml(c.full_name)}${isElected ? '<span class="winner-star">&#9733;</span>' : ''}</span></div>
        <div style="display:flex;align-items:center;gap:8px;margin-bottom:4px;">
          <div class="rc-photo yesno yes" style="width:22px;height:22px;">Y</div>
          <div class="progress-track" style="flex:1;"><div class="progress-fill" style="width:${yesPct}%;"></div></div>
          <span class="rc-stat">${c.yes_votes} &middot; ${yesPct}%</span>
        </div>
        <div style="display:flex;align-items:center;gap:8px;">
          <div class="rc-photo yesno no" style="width:22px;height:22px;">N</div>
          <div class="progress-track" style="flex:1;"><div class="progress-fill" style="width:${noPct}%;background:var(--brick);"></div></div>
          <span class="rc-stat">${c.no_votes} &middot; ${noPct}%</span>
        </div>
        ${!isElected && total > 0 ? '<span class="not-elected-tag">Not elected</span>' : ''}
      </div>
    </div>`;
}

function describeIssue(i) {
  const map = {
    NO_ELIGIBLE_STUDENTS: "No eligible (active) students on the roster.",
    NO_POSITIONS_CONFIGURED: "No positions have been configured.",
    POSITION_HAS_NO_CANDIDATES: `"${i.position_name}" has no candidates.`,
    YES_NO_POSITION_MUST_HAVE_ONE_CANDIDATE: `"${i.position_name}" is YES/NO but doesn't have exactly one candidate.`,
    SINGLE_CHOICE_POSITION_NEEDS_AT_LEAST_TWO_CANDIDATES: `"${i.position_name}" needs at least two candidates for single-choice voting.`,
  };
  return map[i.issue] || i.issue;
}

// ---------------------------------------------------------------------------
// Audit log
// ---------------------------------------------------------------------------

async function renderAudit() {
  const { data, error } = await supabaseClient.from("audit_logs").select("*").order("created_at", { ascending: false }).limit(100);
  if (error) { toast("Failed to load audit log: " + error.message, "error"); return; }

  document.getElementById("auditTableBody").innerHTML = (data || []).map(a => `
    <tr>
      <td>${new Date(a.created_at).toLocaleString()}</td>
      <td>${escapeHtml(a.action)}</td>
      <td>${escapeHtml(a.entity_type || "—")}</td>
      <td><span class="small-muted">${escapeHtml(JSON.stringify(a.metadata || {}))}</span></td>
    </tr>`).join("") || `<tr><td colspan="4" class="small-muted">No actions logged yet.</td></tr>`;
}

// ---------------------------------------------------------------------------
// Boot: resume existing session if present
// ---------------------------------------------------------------------------

(async function boot() {
  const { data } = await supabaseClient.auth.getSession();
  if (data.session) {
    state.session = data.session;
    const { data: profile } = await supabaseClient.from("admin_profiles").select("*").eq("id", data.session.user.id).single();
    if (profile && profile.is_active) {
      state.adminProfile = profile;
      await enterApp();
    }
  }
})();
