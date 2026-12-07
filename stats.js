// Statistik-Logik (reine Funktionen, ohne Datenbank-Zugriff)
function computeStats(games, rounds) {
  const byTime = (a, b) => new Date(a.created_at) - new Date(b.created_at);
  const fin = games.filter(g => g.ended_at).sort((a, b) => new Date(a.ended_at) - new Date(b.ended_at));
  const byGame = {};
  rounds.forEach(r => (byGame[r.game_id] = byGame[r.game_id] || []).push(r));
  Object.values(byGame).forEach(a => a.sort(byTime));

  const P = {};
  const get = n => (P[n] = P[n] || { name: n, games: 0, wins: 0, rounds: 0, points: 0, zeros: 0, best: 0, bestDate: null, bestStreak: 0 });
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
      if (r.points === 0) { p.zeros++; zeros[r.player]++; }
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
if (typeof module !== "undefined") module.exports = { computeStats };
