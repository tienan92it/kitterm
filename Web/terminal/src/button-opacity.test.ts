import { afterEach, describe, expect, it, vi } from "vitest";

import {
  BUTTON_OPACITY_DEFAULT,
  BUTTON_OPACITY_MAX,
  BUTTON_OPACITY_MIN,
  BUTTON_OPACITY_STEP,
  clampButtonOpacity,
  loadSettings,
  saveButtonOpacity,
} from "./settings-store";
import { composite, contrastRatio, parseCss, readSource, resolveColor, rootVariables } from "./theme-contrast-derive";
import { themeTokens } from "./theme-tokens";
import { TERMINAL_THEMES } from "./themes";

const KEY = "kitterm:button-opacity";

const stubLocalStorage = (entries: Record<string, string> = {}) => {
  const store = new Map(Object.entries(entries));
  vi.stubGlobal("localStorage", {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => store.set(key, value),
    removeItem: (key: string) => store.delete(key),
  });
  return store;
};

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("clampButtonOpacity", () => {
  it("runs 20 to 100 by 10, and starts at 60", () => {
    expect([BUTTON_OPACITY_MIN, BUTTON_OPACITY_MAX, BUTTON_OPACITY_STEP, BUTTON_OPACITY_DEFAULT]).toEqual([
      20, 100, 10, 60,
    ]);
  });

  it("clamps to the range and rounds to a step", () => {
    expect(clampButtonOpacity(0)).toBe(20);
    expect(clampButtonOpacity(-40)).toBe(20);
    expect(clampButtonOpacity(110)).toBe(100);
    expect(clampButtonOpacity(64)).toBe(60);
    expect(clampButtonOpacity(66)).toBe(70);
  });

  it("returns the default for what is not a number", () => {
    expect(clampButtonOpacity(Number.NaN)).toBe(60);
    expect(clampButtonOpacity(Number.POSITIVE_INFINITY)).toBe(60);
  });
});

describe("the stored opacity", () => {
  it("is 60 when nothing, an empty value or garbage is stored", () => {
    stubLocalStorage();
    expect(loadSettings().buttonOpacity).toBe(60);
    for (const bad of ["", "  ", "abc", "60%"]) {
      stubLocalStorage({ [KEY]: bad });
      expect(loadSettings().buttonOpacity, JSON.stringify(bad)).toBe(60);
    }
  });

  it("is clamped when it is out of range", () => {
    stubLocalStorage({ [KEY]: "5" });
    expect(loadSettings().buttonOpacity).toBe(20);
    stubLocalStorage({ [KEY]: "900" });
    expect(loadSettings().buttonOpacity).toBe(100);
  });

  it("survives a save and a load", () => {
    const store = stubLocalStorage();
    saveButtonOpacity(30);
    expect(store.get(KEY)).toBe("30");
    expect(loadSettings().buttonOpacity).toBe(30);
    saveButtonOpacity(1000);
    expect(store.get(KEY)).toBe("100");
  });
});

/**
 * `theme-contrast.test.ts` measures the two buttons at their desktop fill. The
 * touch rules swap that fill for one that depends on the setting, so the same
 * floor is held here at every value the setting can take.
 */
describe("the fade", () => {
  const rules = parseCss("styles.css", readSource("styles.css"));
  const declared = (selector: string, name: string): string | undefined =>
    rules.find((r) => r.selector === selector && r.decls.has(name))?.decls.get(name);
  const fill = declared("body.has-extra-keys", "--floating-fill");
  const buttons = [".settings-gear", ".keyboard-toggle"];

  it.each(buttons)("reaches the fill and the border of %s in the touch UI alone", (button) => {
    const touch = `body.has-extra-keys ${button}`;
    expect(declared(touch, "--ui-veil")).toBe("var(--floating-fill)");
    expect(declared(touch, "--ui-border")).toBe("var(--floating-border)");
    expect(declared(button, "background")).toBe("var(--ui-veil)");
    expect(declared(button, "border")).toBe("1px solid var(--ui-border)");
  });

  it.each(buttons)("never fades %s as a whole, which would take the glyph with it", (button) => {
    const faded = rules.filter((r) => r.selector.includes(button) && r.decls.has("opacity"));
    expect(faded.map((r) => `${r.line} ${r.selector}`)).toEqual([]);
  });

  it("leaves the glyph as readable at every value as it is on the bare page", () => {
    const tokens = rootVariables(readSource("tokens.css"));
    for (const theme of TERMINAL_THEMES) {
      const vars = new Map([...tokens, ...Object.entries(themeTokens(theme.colors, { accent: theme.accent }))]);
      const page = resolveColor("var(--ui-bg)", vars);
      const glyph = resolveColor("var(--ui-text)", vars);
      for (let at = BUTTON_OPACITY_MIN; at <= BUTTON_OPACITY_MAX; at += BUTTON_OPACITY_STEP) {
        const painted = composite(resolveColor(fill!.replace("var(--floating-opacity)", `${at}%`), vars), page);
        expect(contrastRatio(glyph, painted), `${theme.id} at ${at}%`).toBeCloseTo(contrastRatio(glyph, page), 1);
      }
    }
  });
});
