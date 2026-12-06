// Mirrors `FavoriteTeam.catalog` in Sources/Streamy/Models/LiveSports.swift. IDs must match so favorites sync with Mac and iOS.

export type Sport = "football" | "cricket";

export interface FavoriteTeam {
  id: string;
  name: string;
  shortName: string;
  sport: Sport;
  league: string;
  logo?: string;
}

export const SPORT_NAMES: Record<Sport, string> = { football: "Football", cricket: "Cricket" };

export const TEAM_CATALOG: readonly FavoriteTeam[] = [
  { id: "arsenal", name: "Arsenal", shortName: "ARS", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/359.png" },
  { id: "chelsea", name: "Chelsea", shortName: "CHE", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/363.png" },
  { id: "liverpool", name: "Liverpool", shortName: "LIV", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/364.png" },
  { id: "man-city", name: "Manchester City", shortName: "MCI", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/382.png" },
  { id: "man-utd", name: "Manchester United", shortName: "MUN", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/360.png" },
  { id: "tottenham", name: "Tottenham Hotspur", shortName: "TOT", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/367.png" },
  { id: "newcastle", name: "Newcastle United", shortName: "NEW", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/361.png" },
  { id: "aston-villa", name: "Aston Villa", shortName: "AVL", sport: "football", league: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/362.png" },
  { id: "real-madrid", name: "Real Madrid", shortName: "RMA", sport: "football", league: "La Liga", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/86.png" },
  { id: "barcelona", name: "Barcelona", shortName: "BAR", sport: "football", league: "La Liga", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/83.png" },
  { id: "atletico", name: "Atlético Madrid", shortName: "ATM", sport: "football", league: "La Liga", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/1068.png" },
  { id: "bayern", name: "Bayern Munich", shortName: "BAY", sport: "football", league: "Bundesliga", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/132.png" },
  { id: "dortmund", name: "Borussia Dortmund", shortName: "BVB", sport: "football", league: "Bundesliga", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/124.png" },
  { id: "leverkusen", name: "Bayer Leverkusen", shortName: "B04", sport: "football", league: "Bundesliga", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/131.png" },
  { id: "psg", name: "Paris Saint-Germain", shortName: "PSG", sport: "football", league: "Ligue 1", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/160.png" },
  { id: "inter-milan", name: "Inter Milan", shortName: "INT", sport: "football", league: "Serie A", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/110.png" },
  { id: "ac-milan", name: "AC Milan", shortName: "ACM", sport: "football", league: "Serie A", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/103.png" },
  { id: "juventus", name: "Juventus", shortName: "JUV", sport: "football", league: "Serie A", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/111.png" },
  { id: "napoli", name: "Napoli", shortName: "NAP", sport: "football", league: "Serie A", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/114.png" },
  { id: "inter-miami", name: "Inter Miami", shortName: "MIA", sport: "football", league: "MLS", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/20232.png" },
  { id: "al-nassr", name: "Al Nassr", shortName: "NAS", sport: "football", league: "Saudi Pro League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/817.png" },
  { id: "mohun-bagan", name: "Mohun Bagan SG", shortName: "MBSG", sport: "football", league: "ISL", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/20774.png" },
  { id: "mumbai-city", name: "Mumbai City", shortName: "MCFC", sport: "football", league: "ISL", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/18002.png" },
  { id: "bengaluru-fc", name: "Bengaluru FC", shortName: "BFC", sport: "football", league: "ISL", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/18851.png" },
  { id: "kerala-blasters", name: "Kerala Blasters", shortName: "KBFC", sport: "football", league: "ISL", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/17997.png" },
  { id: "india-football", name: "India", shortName: "IND", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/ind.png" },
  { id: "argentina-football", name: "Argentina", shortName: "ARG", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/arg.png" },
  { id: "brazil-football", name: "Brazil", shortName: "BRA", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/bra.png" },
  { id: "england-football", name: "England", shortName: "ENG", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/eng.png" },
  { id: "spain-football", name: "Spain", shortName: "ESP", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/esp.png" },
  { id: "france-football", name: "France", shortName: "FRA", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/fra.png" },
  { id: "portugal-football", name: "Portugal", shortName: "POR", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/por.png" },
  { id: "germany-football", name: "Germany", shortName: "GER", sport: "football", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/ger.png" },
  { id: "india-cricket", name: "India", shortName: "IND", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/ind.png" },
  { id: "australia-cricket", name: "Australia", shortName: "AUS", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/aus.png" },
  { id: "england-cricket", name: "England", shortName: "ENG", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/eng.png" },
  { id: "south-africa-cricket", name: "South Africa", shortName: "SA", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/rsa.png" },
  { id: "new-zealand-cricket", name: "New Zealand", shortName: "NZ", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/nzl.png" },
  { id: "pakistan-cricket", name: "Pakistan", shortName: "PAK", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/pak.png" },
  { id: "sri-lanka-cricket", name: "Sri Lanka", shortName: "SL", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/sri.png" },
  { id: "west-indies-cricket", name: "West Indies", shortName: "WI", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/cricket/500/4.png" },
  { id: "afghanistan-cricket", name: "Afghanistan", shortName: "AFG", sport: "cricket", league: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/afg.png" },
  { id: "mi", name: "Mumbai Indians", shortName: "MI", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/MI.png" },
  { id: "csk", name: "Chennai Super Kings", shortName: "CSK", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/CSK.png" },
  { id: "rcb", name: "Royal Challengers Bengaluru", shortName: "RCB", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/RCB.png" },
  { id: "kkr", name: "Kolkata Knight Riders", shortName: "KKR", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/KKR.png" },
  { id: "srh", name: "Sunrisers Hyderabad", shortName: "SRH", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/SRH.png" },
  { id: "rr", name: "Rajasthan Royals", shortName: "RR", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/RR.png" },
  { id: "dc", name: "Delhi Capitals", shortName: "DC", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/DC.png" },
  { id: "pbks", name: "Punjab Kings", shortName: "PBKS", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/PBKS.png" },
  { id: "gt", name: "Gujarat Titans", shortName: "GT", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/GT.png" },
  { id: "lsg", name: "Lucknow Super Giants", shortName: "LSG", sport: "cricket", league: "IPL", logo: "https://scores.iplt20.com/ipl/teamlogos/LSG.png" },
];

/** Catalog teams, plus custom teams added on another device (`custom:<sport>:<slug>`). */
export function teamById(id: string): FavoriteTeam | undefined {
  const known = TEAM_CATALOG.find((t) => t.id === id);
  if (known) return known;
  const [prefix, sport, name] = id.split(":");
  if (prefix !== "custom" || (sport !== "football" && sport !== "cricket") || !name) return undefined;
  return { id, name, shortName: name.slice(0, 3).toUpperCase(), sport, league: "Custom" };
}
