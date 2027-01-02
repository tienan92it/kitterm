import { beforeAll, describe, expect, it, vi } from "vitest";

import { installFakePage, type FakePage } from "./fake-page";
import { type ProjectSummary } from "./sessions-model";

/**
 * A watch-only token (`sessions-workflow`, capability 5): the pulls route
 * is full grade, so a watch page asks no pulls route, prints no pull
 * request state, no `REVIEW` line and no reason for either, as it hides
 * the costs. The stage still comes from `STATE.md` and the sessions.
 *
 * The page starts out of order here: the event feed answers and starts a
 * poll while the profiles route, which says the token is watch-only, has
 * not answered yet. No pulls request may leave before the page knows.
 */

const BASE = "https://github.com/tienan92it/kitterm/pull/";
const kitterm: ProjectSummary = { id: "kitterm", name: "kitterm", root: "/Users/an/Workspace/kitterm", registered: true, knowledge: "docs/goals", pullRequestBase: BASE };
const local: ProjectSummary = { id: "brand", name: "brand-design", root: "/Users/an/Sites/brand-design", registered: true, knowledge: "docs/goals" };

const routes: Record<string, unknown> = {
  "/api/sessions": { ok: true, sessions: [] },
  "/api/projects": { projects: [kitterm, local] },
  "/api/projects/kitterm/knowledge": { ok: true, project: "kitterm", goals: [{ slug: "catalog-sync", goal: "the catalog syncs", status: "waiting", round: 2, budget: 3, pullRequest: 1408, tasks: [{ slug: "thumbnail-clean", state: "pending" }] }] },
  "/api/projects/brand/knowledge": { ok: true, project: "brand", goals: [{ slug: "logo-sheet", status: "active", tasks: [{ slug: "export", state: "pending" }] }] },
  // What the route would say to a full token; a watch page never asks.
  "/api/projects/kitterm/pulls": { ok: true, project: "kitterm", readAt: Date.now(), pulls: [{ number: 1408, state: "open", draft: false, headRefName: "goal/catalog-sync", ci: "passing" }] },
  "/api/approvals": { approvals: [] },
  "/api/archives": { archives: [] },
  "/api/usage/limits": { ok: true, hasReading: false },
};

let page: FakePage;
let releaseProfiles: () => void = () => {};
/** What the page had done before the profiles route answered. */
let early = { painted: 0, pulls: 0, knowledge: 0 };

beforeAll(async () => {
  page = installFakePage(routes);
  vi.stubGlobal("matchMedia", () => ({ matches: false, addEventListener(): void {} }));
  const answer = globalThis.fetch;
  let feedAnswered = false;
  vi.stubGlobal("fetch", async (input: string | URL) => {
    const url = String(input);
    // The daemon answers 403 on the profiles route for a watch token,
    // here only once the test lets it.
    if (url.startsWith("/api/profiles")) {
      await new Promise<void>((resolve) => { releaseProfiles = resolve; });
      return new Response("forbidden", { status: 403 });
    }
    // The feed answers one event at once, which starts a poll; the next
    // request parks.
    if (url.startsWith("/api/events")) {
      if (feedAnswered) return new Promise<Response>(() => {});
      feedAnswered = true;
      return new Response(JSON.stringify({ ok: true, epoch: "e", next: 1, events: [{ type: "session.created" }] }), { status: 200 });
    }
    return answer(input);
  });
  await import("./sessions");
  await page.settle();
  early = { painted: page.root.querySelectorAll(".goal-line").length, pulls: page.requests.filter((u) => u.includes("/pulls")).length, knowledge: page.requests.filter((u) => u.endsWith("/knowledge")).length };
  releaseProfiles();
  await page.settle();
  await page.poll();
  await page.poll();
});

describe("a watch page", () => {
  it("paints from the feed's poll before it knows its grade, and asks no pulls route meanwhile", () => {
    // The poll ran: the goals are read and painted. The pulls are not asked.
    expect(early.knowledge).toBeGreaterThan(0);
    expect(early.painted).toBe(2);
    expect(early.pulls).toBe(0);
  });

  it("asks no pulls route", () => {
    expect(page.requests.filter((u) => u.includes("/pulls"))).toEqual([]);
  });

  it("prints no REVIEW line and no pull request state", () => {
    expect(page.root.querySelector(".review")?.hidden).toBe(true);
    expect(page.root.querySelector(".review-label")?.hidden).toBe(true);
    expect(page.root.querySelector(".review-rows")?.hidden, "the rows go with the header (round 7)").toBe(true);
    expect(page.root.querySelectorAll(".pr-words")).toEqual([]);
    expect(page.root.querySelectorAll(".pr-word")).toEqual([]);
  });

  it("keeps the stage word and the pull request number, and gives no reason for the missing state", () => {
    const goal = page.root.querySelectorAll(".goal-line").find((g) => g.querySelector(".line-name")?.textContent === "catalog-sync")!;
    expect(goal.querySelector(".state")?.textContent).toBe("[blocked]");
    expect(goal.querySelector(".pr")?.textContent).toBe("PR #1408");
    expect(page.root.textContent).not.toContain("pull request states are not read");
    expect(page.root.textContent).not.toContain("Pull request states are not read");
  });
});
