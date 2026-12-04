// The compatibility list's data (built from GitHub issues when the site is published)

export const STATUSES = ["Playable", "Ingame+", "Ingame-", "Menu", "Intro", "Boots", "Crashes", "Broken"];

export const STATUS_CLASS = {
  "Playable": "st-playable",
  "Ingame+": "st-ingameplus",
  "Ingame-": "st-ingameminus",
  "Menu": "st-menu",
  "Intro": "st-intro",
  "Boots": "st-boots",
  "Crashes": "st-crashes",
  "Broken": "st-broken",
};

export const STATUS_TEXT = {
  "Playable": "Can be played start to finish, with only small problems.",
  "Ingame+": "Plays far, with noticeable problems in graphics, sound or speed.",
  "Ingame-": "Gets in game, but problems stop real play.",
  "Menu": "Reaches the menus, but not the game itself.",
  "Intro": "Shows logos or an intro, then stops.",
  "Boots": "Starts, but nothing useful appears.",
  "Crashes": "Hinoki closes or freezes when the game starts.",
  "Broken": "Won't install or start at all.",
};

export const SYSTEM_NAME = { vita: "PS Vita", "3ds": "Nintendo 3DS" };

export async function loadCompat() {
  const response = await fetch("data/compat.json", { cache: "no-cache" });
  if (!response.ok) throw new Error(`The list couldn't load (${response.status})`);
  const data = await response.json();
  data.statuses = data.statuses || STATUSES;
  data.games = data.games || [];
  return data;
}
