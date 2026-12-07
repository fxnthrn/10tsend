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
  const c = st.cols[player];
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
if (typeof module !== "undefined") module.exports = { computeStats, gameState, nextIsPenalty };
