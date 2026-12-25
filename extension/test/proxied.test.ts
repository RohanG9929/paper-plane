// Some sites fetch every stream through one proxy path, `/api/proxy?url=…`, so only the
// link inside tells a master, its variants and the next episode apart.
import { describe, expect, it } from "vitest";
import { classify, wrappedIn } from "../src/classify";
import { choose, keyOf } from "../src/detector";
import { moved, observe, withVideos, type TabState } from "../src/tabs";
import { rows } from "../src/view";
import { replay, seen } from "./fixtures";

const hls = { contentType: "application/vnd.apple.mpegurl" };
const ts = { contentType: "video/mp2t" };
const through = (proxy: string) => (link: string) =>
  `https://${proxy}/api/proxy?origin=${encodeURIComponent("https://embed.example")}&referer=${encodeURIComponent("https://embed.example/")}&url=${encodeURIComponent(link)}`;
const edge = through("edge3.site.example");

const show = "https://cdn.example/3358e43a6f324854934e0a6c5eab0fc0/5c3a0b6272588f6a4bb5a7a0b7304c3e";
const showMaster = edge(`${show}/master.m3u8`);
const playing = [{ src: "blob:https://site.example/1", playing: true, currentTime: 9, duration: 1500 }];

/** What a click sends, or how many videos it would ask about. */
function sent(tab: TabState, now: number): string | number {
  const choice = choose(withVideos(tab, 0, playing).candidates, withVideos(tab, 0, playing).videos, now);
  return choice.kind === "one" ? choice.candidate.url : choice.kind === "several" ? choice.ranked.length : 0;
}

describe("streams through a proxy", () => {
  it("are known by the link inside, without its token", () => {
    expect(wrappedIn(new URL(showMaster))?.href).toBe(`${show}/master.m3u8`);
    expect(keyOf(edge(`${show}/a.m3u8?t=1`))).toBe(keyOf(edge(`${show}/a.m3u8?t=2`)));
    expect(keyOf(edge(`${show}/a.m3u8`))).not.toBe(keyOf(edge(`${show}/b.m3u8`)));
    // Not proxies: a referring page, and a parameter that isn't a link.
    expect(keyOf("https://cdn.example/v.m3u8?referer=https://site.example/a&url=7")).toBe("https://cdn.example/v.m3u8");
  });

  it("are recognised by the extension inside when the proxy's type says nothing", () => {
    expect(classify("https://w.example/?url=https://cdn.example/v/index.m3u8&ref=https://a.example/", "text/plain", "xmlhttprequest")).toBe("hls");
    expect(classify("https://w.example/?url=https://cdn.example/v/s1.ts", "text/vnd.trolltech.linguist", "xmlhttprequest")).toBe("segment");
    expect(classify("https://w.example/?url=https://cdn.example/v/en.vtt", "text/vtt", "xmlhttprequest")).toBeUndefined();
  });

  it("send the master, not the quality the browser picked last", () => {
    const tab = replay([
      seen(showMaster, 1000, hls),
      seen(edge(`${show}/360.m3u8`), 1300, hls),
      seen(edge("https://other-cdn.example/p/1"), 2000, ts),
      seen(edge(`${show}/1080.m3u8`), 90_000, hls), // a better quality, long after the master
      seen(edge("https://other-cdn.example/p/40"), 91_000, ts),
    ]);
    expect(sent(tab, 92_000)).toBe(showMaster);
    expect(tab.candidates.find((c) => c.url === showMaster)?.lastActivity).toBe(91_000);
  });

  it("send the master when all links are tokens in one folder", () => {
    const tab = replay([
      seen(edge("https://w.example/image/AaHLs36qZM"), 1000, hls),
      seen(edge("https://w.example/image/AXLB6oz1uT"), 1400, hls),
      seen(edge("https://w.example/image/AdBTs7A0f0"), 7000, hls),
    ]);
    expect(sent(tab, 8000)).toBe(edge("https://w.example/image/AaHLs36qZM"));
  });

  it("send the new server's stream after a switch, at once", () => {
    const next = edge("https://second.example/image/BBBB");
    const tab = replay([
      seen(showMaster, 1000, hls),
      seen(edge(`${show}/360.m3u8`), 1300, hls),
      seen(next, 4000, hls),
      seen(edge("https://second.example/image/CCCC"), 4200, hls),
    ]);
    expect(sent(tab, 5000)).toBe(next);
  });

  it("send the next episode, even one opened moments later from the same folder", () => {
    const folder = "https://w.example/image";
    let tab = replay([seen(edge(`${folder}/one`), 1000, hls), seen(edge(`${folder}/one-720`), 1200, hls)]);
    tab = moved(tab, 3000);
    tab = [seen(edge(`${folder}/two`), 3500, hls), seen(edge(`${folder}/two-720`), 3700, hls)].reduce(observe, tab);
    expect(sent(tab, 5000)).toBe(edge(`${folder}/two`));
    // And back to the first.
    tab = moved(tab, 6000);
    tab = [seen(edge(`${folder}/one`), 6500, hls), seen(edge(`${folder}/one-720`), 6700, hls)].reduce(observe, tab);
    expect(sent(tab, 7000)).toBe(edge(`${folder}/one`));
  });

  it("keep the page's other streams", () => {
    const direct = "https://live.example/music.m3u8";
    const tab = replay([seen(direct, 500, hls), seen(showMaster, 1000, hls), seen(edge("https://b.example/x/1"), 20_000, hls)]);
    expect(tab.candidates.map((c) => c.url)).toEqual([direct, edge("https://b.example/x/1")]);
  });

  it("are named by the link inside, with a long token cut short", () => {
    const tab = replay([seen(edge(`https://w.example/image/${"A".repeat(200)}`), 0, hls)]);
    expect(rows(tab.candidates, [])[0]).toMatchObject({ label: "HLS stream · w.example", detail: `${"A".repeat(60)}…` });
  });
});
