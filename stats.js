// Spiel- und Statistik-Logik (reine Funktionen, ohne Datenbank-Zugriff)
const _cmpTime = (a, b) => new Date(a.created_at) - new Date(b.created_at);

// Zustand eines Spiels aus seinen Runden.
// Regeln: Wer das Ziel erreicht, löst die "letzte Runde" aus. Alle anderen dürfen danach noch einmal werfen,
// dann gewinnt, wer die meisten Punkte hat. 3x Null in Folge = -500 (siehe nextIsPenalty).
function gameState(g, allRounds) {
  const rs = allRounds.filter(r => r.game_id === g.id).sort(_cmpTime);
  const names = g.player_names;
  const totals = {}, counts = {}, cols = {}, last = {};
  names.forEach(p => { totals[p] = 0; counts[p] = 0; cols[p] = []; last[p] = false; });
  let trigger = null;
  for (const r of rs) {
    totals[r.player] += r.points; counts[r.player]++;
    cols[r.player].push({ pts: r.points, total: totals[r.player] });
    if (trigger && r.player !== trigger) last[r.player] = true;
    if (!trigger && totals[r.player] >= g.target) trigger = r.player;
  }
  const waiting = trigger ? names.filter(p => p !== trigger && !last[p]) : [];
  const done = !!trigger && waiting.length === 0;
  const pool = trigger ? waiting : names;
  const next = pool.length ? pool.reduce((a, b) => (counts[b] < counts[a] ? b : a)) : null;
  const leader = names.reduce((a, b) => (totals[b] > totals[a] ? b : a));
  const winner = done ? leader : null;
  return { rs, totals, counts, cols, next, trigger, waiting, done, leader, winner };
}

// Zählt eine Null jetzt als dritte in Folge? (letzte zwei Runden des Spielers waren beide genau 0)
function nextIsPenalty(st, player) {
  const c = player && st.cols[player];
  if (!c) return false;
  return c.length >= 2 && c[c.length - 1].pts === 0 && c[c.length - 2].pts === 0;
}

function computeStats(games, rounds) {
  const fin = games.filter(g => g.ended_at).sort((a, b) => new Date(a.ended_at) - new Date(b.ended_at));
  const byGame = {};
  rounds.forEach(r => (byGame[r.game_id] = byGame[r.game_id] || []).push(r));
  Object.values(byGame).forEach(a => a.sort(_cmpTime));

  const P = {};
  const get = n => (P[n] = P[n] || { name: n, games: 0, wins: 0, rounds: 0, points: 0, zeros: 0, penalties: 0, best: 0, bestDate: null, bestStreak: 0 });
  const cur = {};
  const rec = { best: null, fastest: null, comeback: null, mostZeros: null };

  for (const g of fin) {
    const rs = byGame[g.id] || [];
    g.player_names.forEach(n => { get(n).games++; if (cur[n] === undefined) cur[n] = 0; });
    get(g.winner).wins++;
    g.player_names.forEach(n => {
      cur[n] = n === g.winner ? cur[n] + 1 : 0;
      get(n).bestStreak = Math.max(get(n).bestStreak, cur[n]);
    });

    const totals = {}; const zeros = {};
    g.player_names.forEach(n => { totals[n] = 0; zeros[n] = 0; });
    let maxDeficit = 0;
    for (const r of rs) {
      const p = get(r.player);
      p.rounds++; p.points += r.points;
      if (r.points <= 0) { p.zeros++; zeros[r.player]++; }   // Null, auch die mit Strafe
      if (r.points < 0) p.penalties++;
      if (r.points > p.best) { p.best = r.points; p.bestDate = r.created_at; }
      if (!rec.best || r.points > rec.best.points) rec.best = { points: r.points, player: r.player, date: r.created_at };
      totals[r.player] += r.points;
      const others = g.player_names.filter(n => n !== g.winner).map(n => totals[n]);
      if (others.length) maxDeficit = Math.max(maxDeficit, Math.max(...others) - totals[g.winner]);
    }
    const winnerRounds = rs.filter(r => r.player === g.winner).length;
    if (winnerRounds && (!rec.fastest || winnerRounds < rec.fastest.rounds))
      rec.fastest = { rounds: winnerRounds, player: g.winner, date: g.ended_at };
    if (maxDeficit > 0 && (!rec.comeback || maxDeficit > rec.comeback.deficit))
      rec.comeback = { deficit: maxDeficit, player: g.winner, date: g.ended_at };
    for (const n of g.player_names)
      if (zeros[n] > 0 && (!rec.mostZeros || zeros[n] > rec.mostZeros.count))
        rec.mostZeros = { count: zeros[n], player: n, date: g.ended_at };
  }
  const players = Object.values(P).sort((a, b) => b.wins - a.wins || a.name.localeCompare(b.name));
  return { players, records: rec, gamesCount: fin.length };
}

// Zusätzliche Auswertungen für die Statistik-Seite (Verteilung, Spannung, Auszeichnungen)
const BUCKETS = ["Null", "50–300", "350–600", "650–1.000", "1.050–2.000", "2.050+"];
const _bucket = p => p <= 0 ? 0 : p <= 300 ? 1 : p <= 600 ? 2 : p <= 1000 ? 3 : p <= 2000 ? 4 : 5;
function extraStats(games, rounds) {
  const fin = games.filter(g => g.ended_at).sort((a, b) => new Date(a.ended_at) - new Date(b.ended_at));
  const E = {};
  const get = n => (E[n] = E[n] || { name: n, buckets: [0, 0, 0, 0, 0, 0], throws: 0, konterChances: 0, konterWins: 0, maxDeficitWon: 0, winRounds: [], nullFree: 0, nearPen: 0 });
  const F = {}; const rec = { narrow: null, widest: null, mostLead: null, nullFree: null };
  let halfN = 0, halfW = 0, leadSum = 0, leadGames = 0;
  for (const g of fin) {
    const st = gameState(g, rounds);
    if (!st.rs.length) continue;
    g.player_names.forEach(get);
    for (const r of st.rs) { const e = get(r.player); e.buckets[_bucket(r.points)]++; e.throws++; }
    // Abstand
    const others = g.player_names.filter(n => n !== g.winner);
    const margin = st.totals[g.winner] - Math.max(...others.map(n => st.totals[n]));
    if (margin > 0) {
      if (!rec.narrow || margin < rec.narrow.margin) rec.narrow = { margin, player: g.winner, date: g.ended_at };
      if (!rec.widest || margin > rec.widest.margin) rec.widest = { margin, player: g.winner, date: g.ended_at };
    }
    // Konter: Gegner hat das Ziel zuerst erreicht und der Rest durfte noch einmal werfen
    if (st.trigger) for (const p of g.player_names)
      if (p !== st.trigger && st.counts[p] === st.counts[st.trigger]) { const e = get(p); e.konterChances++; if (g.winner === p) e.konterWins++; }
    // Halbzeit-Orakel
    const minR = Math.min(...g.player_names.map(p => st.counts[p]));
    const k = Math.floor(minR / 2);
    if (k >= 1) {
      const t = g.player_names.map(p => [p, st.cols[p][k - 1].total]).sort((a, b) => b[1] - a[1]);
      if (t[0][1] > t[1][1]) { halfN++; if (t[0][0] === g.winner) halfW++; }
    }
    // Werfer-Vorteil (wer zuerst in player_names steht, wirft zuerst)
    const f0 = g.player_names[0]; const fe = (F[f0] = F[f0] || { name: f0, games: 0, wins: 0 });
    fe.games++; if (g.winner === f0) fe.wins++;
    // Führungswechsel (nur 2 Spieler)
    if (g.player_names.length === 2 && minR >= 1) {
      const [a, b] = g.player_names; let sign = 0, ch = 0;
      for (let i = 0; i < minR; i++) { const d = st.cols[a][i].total - st.cols[b][i].total; const sg = Math.sign(d); if (sg !== 0) { if (sign !== 0 && sg !== sign) ch++; sign = sg; } }
      leadSum += ch; leadGames++;
      if (!rec.mostLead || ch > rec.mostLead.count) rec.mostLead = { count: ch, date: g.ended_at, players: g.player_names };
    }
    // Siegrunden und größter Rückstand des Siegers
    get(g.winner).winRounds.push(st.counts[g.winner]);
    let def = 0;
    for (let i = 0; i < minR; i++) { const w = st.cols[g.winner][i].total; const o = Math.max(...others.map(n => st.cols[n][i].total)); def = Math.max(def, o - w); }
    get(g.winner).maxDeficitWon = Math.max(get(g.winner).maxDeficitWon, def);
    // Serie ohne Null, Beinahe-Strafen
    for (const p of g.player_names) {
      const e = get(p); let run = 0;
      st.cols[p].forEach((c, i) => {
        if (c.pts > 0) { run++; if (run > e.nullFree) e.nullFree = run; } else run = 0;
        if (i >= 2 && c.pts > 0 && st.cols[p][i - 1].pts === 0 && st.cols[p][i - 2].pts === 0) e.nearPen++;
      });
      if (!rec.nullFree || e.nullFree > rec.nullFree.count) rec.nullFree = { count: e.nullFree, player: p };
    }
  }
  const players = Object.values(E);
  return { players, buckets: BUCKETS, records: rec, half: { n: halfN, w: halfW }, first: Object.values(F), leadAvg: leadGames ? leadSum / leadGames : 0 };
}


// Verlauf über die Zeit: Stand nach jedem beendeten Spiel (laufend seit dem ersten Spiel)
function timeSeries(games, rounds) {
  const fin = games.filter(g => g.ended_at).sort((a, b) => new Date(a.ended_at) - new Date(b.ended_at));
  const names = []; fin.forEach(g => g.player_names.forEach(n => { if (!names.includes(n)) names.push(n); }));
  const A = {}; names.forEach(n => (A[n] = { wins: 0, games: 0, rounds: 0, points: 0, zeros: 0, pen: 0, best: 0 }));
  const T = [];
  fin.forEach((g, i) => {
    const st = gameState(g, rounds);
    g.player_names.forEach(n => A[n].games++);
    if (A[g.winner]) A[g.winner].wins++;
    st.rs.forEach(r => { const a = A[r.player]; a.rounds++; a.points += r.points; if (r.points <= 0) a.zeros++; if (r.points < 0) a.pen++; if (r.points > a.best) a.best = r.points; });
    const snap = {};
    names.forEach(n => (snap[n] = Object.assign({}, A[n], { end: st.totals[n] == null ? null : st.totals[n], won: g.winner === n, played: g.player_names.includes(n) })));
    T.push({ i: i + 1, id: g.id, winner: g.winner, snap });
  });
  return { names, T };
}
function tsValues(ts, key, n) {
  return ts.T.map((t, i) => {
    const s = t.snap[n];
    switch (key) {
      case "wins": return s.wins;
      case "winrate": return s.games ? s.wins / s.games * 100 : null;
      case "avg": return s.rounds ? s.points / s.rounds : null;
      case "zeros": return s.rounds ? s.zeros / s.rounds * 100 : null;
      case "pen": return s.pen;
      case "best": return s.best;
      case "form": case "endpts": {
        const w = key === "form" ? 10 : 5; let c = 0, sum = 0;
        for (let k = Math.max(0, i - w + 1); k <= i; k++) { const q = ts.T[k].snap[n]; if (!q.played) continue; if (key === "form") { c++; if (q.won) sum++; } else if (q.end != null) { c++; sum += q.end; } }
        return c ? (key === "form" ? sum / c * 100 : sum / c) : null;
      }
    }
    return null;
  });
}

if (typeof module !== "undefined") module.exports = { computeStats, gameState, nextIsPenalty, extraStats, timeSeries, tsValues };
