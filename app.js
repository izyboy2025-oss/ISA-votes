// ===========================================================================
// Student Voting Portal — application logic
//
// Nothing here is trusted. Every screen transition reflects what the
// database told us via RPC; the browser never decides eligibility, ballot
// completeness, or election state on its own (see blueprint section 50).
// ===========================================================================

const ERROR_MESSAGES = {
  INDEX_NUMBER_REQUIRED: "Please enter your index number.",
  STUDENT_NOT_FOUND: "We couldn't find that index number on the student roster.",
  STUDENT_NOT_ELIGIBLE: "This index number is not currently eligible to vote.",
  NO_ELECTION_AVAILABLE: "There is no election available to vote in right now.",
  VOTING_NOT_OPEN: "Voting is not currently open.",
  ALREADY_VOTED: "Our records show you've already voted in this election.",
  SESSION_INVALID: "Your voting session is no longer valid. Please verify again.",
  SESSION_ALREADY_USED: "This voting session has already been used.",
  SESSION_EXPIRED: "Your voting session expired. Please verify again.",
  BALLOT_MALFORMED: "Something went wrong preparing your ballot. Please try again.",
  REQUIRED_POSITION_MISSING: "Please answer every required position before submitting.",
  UNKNOWN_POSITION: "Your ballot referenced a position that isn't part of this election.",
  INVALID_CANDIDATE: "One of your selections isn't valid for this ballot.",
  YES_NO_ANSWER_REQUIRED: "Please choose YES or NO for that position.",
  UNEXPECTED_ANSWER_VALUE: "Something went wrong with your ballot. Please try again.",
  DUPLICATE_POSITION_ANSWER: "A position was answered more than once. Please try again.",
  SUBMISSION_FAILED: "We couldn't record your vote. Please try again.",
};

function friendlyError(code) {
  return ERROR_MESSAGES[code] || "Something went wrong. Please try again.";
}

const screens = ["entry", "loading", "ballot", "review", "confirm", "message"];
function showScreen(name) {
  for (const s of screens) {
    document.getElementById(`screen-${s}`).style.display = (s === name) ? "block" : "none";
  }
}

function showError(elId, message) {
  const el = document.getElementById(elId);
  el.textContent = message;
  el.classList.add("visible");
}
function hideError(elId) {
  const el = document.getElementById(elId);
  el.classList.remove("visible");
}

// In-memory state only — never persisted to localStorage/sessionStorage.
let state = {
  sessionToken: null,
  electionName: null,
  studentName: null,
  positions: [],       // from get_active_ballot()
  selections: {},       // position_id -> { candidate_id, answer }
};

function initials(name) {
  if (!name) return "?";
  return name.trim().split(/\s+/).slice(0, 2).map(w => w[0].toUpperCase()).join("");
}

function renderVoterBanner(elId) {
  const el = document.getElementById(elId);
  if (!el || !state.studentName) return;
  const firstName = state.studentName.trim().split(/\s+/)[0];
  el.innerHTML = `<span class="avatar">${initials(state.studentName)}</span><span>Voting as <strong>${escapeHtml(firstName)}</strong></span>`;
}

// ---------------------------------------------------------------------------
// Boot: check election state before showing the entry form, so students see
// an accurate status pill (or the closed/published message) immediately.
// ---------------------------------------------------------------------------

async function boot() {
  const { data, error } = await supabaseClient.rpc("get_election_state");
  if (error) {
    showError("entryError", "Unable to reach the election server. Please try again shortly.");
    return;
  }

  if (data.election_id) {
    document.getElementById("electionYearTag").textContent = data.name || "";
  }

  if (data.state === "RESULTS_PUBLISHED" || data.state === "CLOSED") {
    await renderPublishedResults(data);
    return;
  }

  if (data.state === "VOTING_CLOSED") {
    showScreen("message");
    document.getElementById("messageTitle").textContent = "Voting has ended";
    document.getElementById("messageBody").textContent =
      "Voting is closed. Results have not yet been released by the election administrators.";
    return;
  }

  if (data.state === "NO_ELECTION") {
    showScreen("message");
    document.getElementById("messageTitle").textContent = "No election is currently running";
    document.getElementById("messageBody").textContent =
      "Please check back later.";
    return;
  }

  // VOTING_OPEN — show the normal entry screen with an "open" pill.
  const pill = document.getElementById("entryStatusPill");
  pill.innerHTML = `<span class="status-pill open">&#9679; Voting open</span>`;
  showScreen("entry");
}

async function renderPublishedResults(stateData) {
  showScreen("message");
  document.getElementById("messageTitle").textContent = "Results have been released";
  document.getElementById("messageBody").textContent =
    `Final results for ${stateData.name || "this election"} are shown below.`;

  const { data, error } = await supabaseClient.rpc("get_public_results");
  const container = document.getElementById("resultsContainer");
  const shareBtn = document.getElementById("shareResultsBtn");

  if (error || !data.ok) {
    container.innerHTML = `<p class="sub">Results are not available right now.</p>`;
    shareBtn.style.display = "none";
    return;
  }

  container.innerHTML = data.positions.map(renderResultPosition).join("");

  shareBtn.style.display = "block";
  shareBtn.onclick = () => downloadResultsPdf(data);
}

async function downloadResultsPdf(data) {
  const shareBtn = document.getElementById("shareResultsBtn");
  const originalLabel = shareBtn.textContent;
  shareBtn.disabled = true;
  shareBtn.textContent = "Preparing PDF…";

  try {
    const photoDataUrls = await preloadCandidatePhotos(data.positions);

    const { jsPDF } = window.jspdf;
    const doc = new jsPDF({ unit: "pt", format: "a4" });
    const pageWidth = doc.internal.pageSize.getWidth();
    const pageHeight = doc.internal.pageSize.getHeight();
    const marginX = 48;
    const photoSize = 20;
    let y = 56;

    const ensureSpace = (needed) => {
      if (y + needed > pageHeight - 48) { doc.addPage(); y = 56; }
    };

    doc.setFont("helvetica", "bold");
    doc.setFontSize(18);
    doc.text(data.election_name || "Election Results", marginX, y);
    y += 22;

    doc.setFont("helvetica", "normal");
    doc.setFontSize(10);
    doc.setTextColor(90, 102, 133);
    const publishedText = data.results_published_at
      ? `Results published ${new Date(data.results_published_at).toLocaleString()}`
      : "Official results";
    doc.text(publishedText, marginX, y);
    y += 26;
    doc.setTextColor(27, 42, 74);

    data.positions.forEach(pos => {
      ensureSpace(40);

      doc.setFont("helvetica", "bold");
      doc.setFontSize(13);
      doc.text(pos.position_name, marginX, y);
      y += 20;

      const isYesNo = pos.voting_type === "YES_NO";
      const total = isYesNo
        ? pos.candidates.reduce((s, c) => s + c.yes_votes + c.no_votes, 0)
        : pos.candidates.reduce((s, c) => s + c.votes, 0);

      doc.setFont("helvetica", "normal");
      doc.setFontSize(10);

      const drawCandidatePhoto = (c) => {
        const dataUrl = photoDataUrls[c.candidate_id];
        if (!dataUrl) return false;
        try {
          doc.addImage(dataUrl, imageFormatFromDataUrl(dataUrl), marginX + 12, y - 14, photoSize, photoSize);
          return true;
        } catch (e) {
          return false;
        }
      };

      if (isYesNo) {
        const c = pos.candidates[0];
        if (c) {
          ensureSpace(40);
          const hasPhoto = drawCandidatePhoto(c);
          const textX = marginX + 12 + (hasPhoto ? photoSize + 8 : 0);
          const yesPct = total > 0 ? Math.round((c.yes_votes / total) * 100) : 0;
          const noPct = total > 0 ? Math.round((c.no_votes / total) * 100) : 0;
          const isElected = c.yes_votes > c.no_votes;
          doc.text(`${c.full_name}${isElected ? "  (ELECTED)" : "  (NOT ELECTED)"}`, textX, y);
          y += 15;
          doc.text(`YES: ${c.yes_votes} (${yesPct}%)     NO: ${c.no_votes} (${noPct}%)`, textX, y);
          y += 18;
        }
      } else {
        pos.candidates.forEach(c => {
          ensureSpace(24);
          const hasPhoto = drawCandidatePhoto(c);
          const textX = marginX + 12 + (hasPhoto ? photoSize + 8 : 0);
          const pct = total > 0 ? Math.round((c.votes / total) * 100) : 0;
          const isWinner = c.candidate_id === pos.winner_candidate_id;
          doc.text(`${c.full_name}${isWinner ? "  (WINNER)" : ""} — ${c.votes} vote${c.votes === 1 ? "" : "s"} (${pct}%)`, textX, y);
          y += Math.max(photoSize + 4, 16);
        });
        y += 4;
      }

      doc.setDrawColor(225, 227, 232);
      doc.line(marginX, y, pageWidth - marginX, y);
      y += 18;
    });

    const fileName = `${(data.election_name || "election-results").replace(/[^a-z0-9]+/gi, "-").toLowerCase()}.pdf`;
    doc.save(fileName);
  } finally {
    shareBtn.disabled = false;
    shareBtn.textContent = originalLabel;
  }
}

async function preloadCandidatePhotos(positions) {
  const entries = [];
  positions.forEach(pos => {
    pos.candidates.forEach(c => {
      if (c.photo_path) entries.push([c.candidate_id, resolvePhotoUrl(c.photo_path)]);
    });
  });

  const result = {};
  await Promise.all(entries.map(async ([candidateId, url]) => {
    const dataUrl = await fetchImageAsDataUrl(url);
    if (dataUrl) result[candidateId] = dataUrl;
  }));
  return result;
}

async function fetchImageAsDataUrl(url) {
  try {
    const response = await fetch(url);
    if (!response.ok) return null;
    const blob = await response.blob();
    return await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onloadend = () => resolve(reader.result);
      reader.onerror = reject;
      reader.readAsDataURL(blob);
    });
  } catch (e) {
    return null; // Photo couldn't be fetched (network/CORS) — PDF falls back to text-only for that candidate.
  }
}

function imageFormatFromDataUrl(dataUrl) {
  if (dataUrl.startsWith("data:image/png")) return "PNG";
  if (dataUrl.startsWith("data:image/webp")) return "WEBP";
  return "JPEG";
}

function renderResultPosition(pos) {
  const isYesNo = pos.voting_type === "YES_NO";
  const total = isYesNo
    ? pos.candidates.reduce((sum, c) => sum + c.yes_votes + c.no_votes, 0)
    : pos.candidates.reduce((sum, c) => sum + c.votes, 0);

  const rows = isYesNo
    ? renderYesNoResultRows(pos, total)
    : pos.candidates.map(c => renderCandidateResultRow(c, pos.winner_candidate_id, total)).join("");

  return `
    <div class="result-position">
      <div class="rp-header">
        <span class="rp-name">${escapeHtml(pos.position_name)}</span>
        <span class="rp-total">${total} vote${total === 1 ? '' : 's'}</span>
      </div>
      ${rows}
    </div>`;
}

function renderCandidateResultRow(c, winnerId, total) {
  const isWinner = c.candidate_id === winnerId;
  const pct = total > 0 ? Math.round((c.votes / total) * 100) : 0;
  const photo = c.photo_path
    ? `<img class="rc-photo" src="${resolvePhotoUrl(c.photo_path)}" alt="" />`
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

function renderYesNoResultRows(pos, total) {
  const c = pos.candidates[0];
  if (!c) return `<p class="sub">No candidate configured.</p>`;
  const yesPct = total > 0 ? Math.round((c.yes_votes / total) * 100) : 0;
  const noPct = total > 0 ? Math.round((c.no_votes / total) * 100) : 0;
  const isElected = c.yes_votes > c.no_votes;
  const photo = c.photo_path
    ? `<img class="rc-photo" src="${resolvePhotoUrl(c.photo_path)}" alt="" />`
    : `<div class="rc-photo"></div>`;
  return `
    <div class="result-candidate ${isElected ? 'winner' : ''}">
      ${photo}
      <div class="rc-body">
        <div class="rc-toprow">
          <span class="rc-name">${escapeHtml(c.full_name)}${isElected ? '<span class="winner-star">&#9733;</span>' : ''}</span>
        </div>
        <div style="display:flex;align-items:center;gap:8px;margin-bottom:4px;">
          <div class="rc-photo yesno yes" style="width:24px;height:24px;border-radius:6px;">Y</div>
          <div class="progress-track" style="flex:1;"><div class="progress-fill" style="width:${yesPct}%;"></div></div>
          <span class="rc-stat">${c.yes_votes} &middot; ${yesPct}%</span>
        </div>
        <div style="display:flex;align-items:center;gap:8px;">
          <div class="rc-photo yesno no" style="width:24px;height:24px;border-radius:6px;">N</div>
          <div class="progress-track" style="flex:1;"><div class="progress-fill" style="width:${noPct}%;background:var(--brick);"></div></div>
          <span class="rc-stat">${c.no_votes} &middot; ${noPct}%</span>
        </div>
        ${!isElected ? '<span class="not-elected-tag">Not elected</span>' : ''}
      </div>
    </div>`;
}

function escapeHtml(str) {
  const div = document.createElement("div");
  div.textContent = str ?? "";
  return div.innerHTML;
}

// ---------------------------------------------------------------------------
// Step 1: verify index number
// ---------------------------------------------------------------------------

document.getElementById("verifyBtn").addEventListener("click", verifyVoter);
document.getElementById("indexInput").addEventListener("keydown", (e) => {
  if (e.key === "Enter") verifyVoter();
});

async function verifyVoter() {
  hideError("entryError");
  const indexNumber = document.getElementById("indexInput").value.trim();
  const btn = document.getElementById("verifyBtn");
  btn.disabled = true;

  const { data, error } = await supabaseClient.rpc("verify_voter", { p_index_number: indexNumber });
  btn.disabled = false;

  if (error) {
    showError("entryError", "Unable to reach the election server. Please try again.");
    return;
  }
  if (!data.ok) {
    showError("entryError", friendlyError(data.error));
    return;
  }

  state.sessionToken = data.session_token;
  state.electionName = data.election_name;
  state.studentName = data.student_display_name;

  await loadBallot();
}

// ---------------------------------------------------------------------------
// Step 2: load ballot
// ---------------------------------------------------------------------------

async function loadBallot() {
  showScreen("loading");

  const { data, error } = await supabaseClient.rpc("get_active_ballot", {
    p_session_token: state.sessionToken,
  });

  if (error || !data.ok) {
    showScreen("entry");
    showError("entryError", friendlyError(data?.error));
    return;
  }

  state.positions = data.positions;
  state.studentName = data.student_display_name || state.studentName;
  state.selections = {};
  renderBallot();
  renderVoterBanner("ballotVoterBanner");
  showScreen("ballot");
}

function renderBallot() {
  hideError("ballotError");
  const container = document.getElementById("positionsContainer");
  container.innerHTML = state.positions.map((pos, i) => renderPositionBlock(pos, i)).join("");

  // Wire up option click handlers.
  container.querySelectorAll(".option").forEach(optEl => {
    optEl.addEventListener("click", () => selectOption(optEl));
  });
}

function renderPositionBlock(pos, index) {
  const options = pos.voting_type === "YES_NO"
    ? renderYesNoOptions(pos)
    : pos.candidates.map(c => renderCandidateOption(pos, c)).join("");

  const accentClass = `accent-${(index % 6) + 1}`;

  return `
    <div class="position-block ${accentClass}" data-position-id="${pos.id}">
      <p class="position-name">${escapeHtml(pos.name)}${pos.is_required ? '<span class="required-tag">REQUIRED</span>' : ''}</p>
      ${pos.description ? `<p class="position-desc">${escapeHtml(pos.description)}</p>` : ''}
      ${options}
      <p class="position-error" data-error-for="${pos.id}">Please make a selection for this position.</p>
    </div>`;
}

function renderCandidateOption(pos, c) {
  const photo = c.photo_path
    ? `<img class="opt-photo" src="${resolvePhotoUrl(c.photo_path)}" alt="" />`
    : `<div class="opt-photo"></div>`;
  return `
    <label class="option" data-position-id="${pos.id}" data-candidate-id="${c.id}">
      <input type="radio" name="pos-${pos.id}" />
      ${photo}
      <div>
        <div class="opt-name">${escapeHtml(c.full_name)}${c.symbol ? ' &middot; ' + escapeHtml(c.symbol) : ''}</div>
        ${c.short_bio ? `<div class="opt-bio">${escapeHtml(c.short_bio)}</div>` : ''}
      </div>
    </label>`;
}

function renderYesNoOptions(pos) {
  const c = pos.candidates[0];
  if (!c) return `<p class="position-desc">No candidate configured for this position.</p>`;
  const photo = c.photo_path
    ? `<img class="opt-photo" src="${resolvePhotoUrl(c.photo_path)}" alt="" />`
    : `<div class="opt-photo"></div>`;
  return `
    <div class="candidate-info" style="display:flex;align-items:center;gap:14px;padding:4px 2px 14px;">
      ${photo}
      <div>
        <div class="opt-name">${escapeHtml(c.full_name)}${c.symbol ? ' &middot; ' + escapeHtml(c.symbol) : ''}</div>
        ${c.short_bio ? `<div class="opt-bio">${escapeHtml(c.short_bio)}</div>` : ''}
      </div>
    </div>
    <label class="option" data-position-id="${pos.id}" data-candidate-id="${c.id}" data-answer="YES">
      <input type="radio" name="pos-${pos.id}" /> <div class="opt-name">YES</div>
    </label>
    <label class="option" data-position-id="${pos.id}" data-candidate-id="${c.id}" data-answer="NO">
      <input type="radio" name="pos-${pos.id}" /> <div class="opt-name">NO</div>
    </label>`;
}

function resolvePhotoUrl(path) {
  const { data } = supabaseClient.storage.from("candidate-images").getPublicUrl(path);
  return data.publicUrl;
}

function selectOption(optEl) {
  const positionId = optEl.getAttribute("data-position-id");
  const candidateId = optEl.getAttribute("data-candidate-id");
  const answer = optEl.getAttribute("data-answer") || null;

  // Clear sibling selection state within this position.
  document.querySelectorAll(`.option[data-position-id="${positionId}"]`).forEach(el => {
    el.classList.remove("selected");
    el.querySelector("input").checked = false;
  });
  optEl.classList.add("selected");
  optEl.querySelector("input").checked = true;

  state.selections[positionId] = { candidate_id: candidateId, answer };

  const errEl = document.querySelector(`.position-error[data-error-for="${positionId}"]`);
  if (errEl) errEl.classList.remove("visible");
}

// ---------------------------------------------------------------------------
// Step 3: client-side completeness check, then review screen
// (server re-validates everything regardless — section 10).
// ---------------------------------------------------------------------------

document.getElementById("reviewBtn").addEventListener("click", () => {
  hideError("ballotError");
  let missing = [];

  for (const pos of state.positions) {
    if (pos.is_required && !state.selections[pos.id]) {
      missing.push(pos.id);
    }
  }

  if (missing.length > 0) {
    for (const posId of missing) {
      const errEl = document.querySelector(`.position-error[data-error-for="${posId}"]`);
      if (errEl) errEl.classList.add("visible");
    }
    showError("ballotError", "Please complete every required position before continuing.");
    document.querySelector(`.position-error.visible`)?.scrollIntoView({ behavior: "smooth", block: "center" });
    return;
  }

  renderReview();
  renderVoterBanner("reviewVoterBanner");
  showScreen("review");
});

function renderReview() {
  const container = document.getElementById("reviewContainer");
  container.innerHTML = state.positions
    .filter(pos => state.selections[pos.id])
    .map(pos => {
      const sel = state.selections[pos.id];

      if (pos.voting_type === "YES_NO") {
        const cand = pos.candidates.find(c => c.id === sel.candidate_id);
        const isYes = sel.answer === "YES";
        const photo = (cand && cand.photo_path)
          ? `<img class="rr-photo" src="${resolvePhotoUrl(cand.photo_path)}" alt="" />`
          : `<div class="rr-photo yesno ${isYes ? 'yes' : 'no'}">${isYes ? 'YES' : 'NO'}</div>`;
        return `
          <div class="review-row">
            ${photo}
            <div class="rr-body">
              <div class="rr-position">${escapeHtml(pos.name)}${cand ? ' &middot; ' + escapeHtml(cand.full_name) : ''}</div>
              <div class="rr-choice">${sel.answer}</div>
            </div>
          </div>`;
      }

      const cand = pos.candidates.find(c => c.id === sel.candidate_id);
      const photo = cand && cand.photo_path
        ? `<img class="rr-photo" src="${resolvePhotoUrl(cand.photo_path)}" alt="" />`
        : `<div class="rr-photo"></div>`;
      return `
        <div class="review-row">
          ${photo}
          <div class="rr-body">
            <div class="rr-position">${escapeHtml(pos.name)}</div>
            <div class="rr-choice">${cand ? escapeHtml(cand.full_name) : '—'}</div>
          </div>
        </div>`;
    }).join("");
}

document.getElementById("backBtn").addEventListener("click", () => showScreen("ballot"));

// ---------------------------------------------------------------------------
// Step 4: final submission
// ---------------------------------------------------------------------------

document.getElementById("submitBtn").addEventListener("click", submitBallot);

async function submitBallot() {
  hideError("reviewError");
  const btn = document.getElementById("submitBtn");
  btn.disabled = true;
  btn.textContent = "Submitting…";

  const answers = Object.entries(state.selections).map(([position_id, sel]) => ({
    position_id,
    candidate_id: sel.candidate_id,
    answer: sel.answer,
  }));

  const { data, error } = await supabaseClient.rpc("submit_ballot", {
    p_session_token: state.sessionToken,
    p_answers: answers,
  });

  btn.disabled = false;
  btn.textContent = "Submit final vote";

  if (error) {
    showError("reviewError", "Unable to reach the election server. Please try again.");
    return;
  }

  if (!data.ok) {
    showError("reviewError", friendlyError(data.error));
    if (data.error === "ALREADY_VOTED" || data.error === "SESSION_EXPIRED" || data.error === "SESSION_ALREADY_USED") {
      // Nothing left to do on this session; send them back to start.
      setTimeout(() => { showScreen("entry"); }, 2500);
    }
    return;
  }

  showScreen("confirm");
}

boot();
