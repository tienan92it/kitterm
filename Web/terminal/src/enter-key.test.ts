import { describe, expect, it } from "vitest";

import { DEFAULT_LAYOUT, keyBytes, repeatsOnHold } from "./extra-keys";
import { introSections } from "./intro";

const row = DEFAULT_LAYOUT[0];
const enter = row.find((key) => key.label === "Enter")!;

describe("the Enter key of the row", () => {
  it("sits between the right arrow and the two file controls", () => {
    expect(row.map((key) => key.label)).toEqual([
      "Esc",
      "Tab",
      "Ctrl",
      "⌃C",
      "Left",
      "Up",
      "Down",
      "Right",
      "Enter",
      "Browse files on this machine",
      "Attach a file",
    ]);
  });

  it("is drawn, so its label is its accessible name", () => {
    expect(enter).toEqual({ kind: "key", label: "Enter", key: "Enter", icon: "enter" });
  });

  // Without a case of its own the default branch types the word "Enter".
  it("sends a carriage return, whatever the cursor-keys mode", () => {
    const spec = { key: "Enter", ctrl: false, alt: false };
    expect(keyBytes(spec, false)).toBe("\r");
    expect(keyBytes(spec, true)).toBe("\r");
  });

  it("is still a carriage return after a sticky Ctrl, as on a keyboard", () => {
    expect(keyBytes({ key: "Enter", ctrl: true, alt: false })).toBe("\r");
  });

  // A held Enter would run a command, or answer a prompt, many times.
  it("does not repeat on hold", () => {
    expect(repeatsOnHold(enter)).toBe(false);
  });

  it("is named in the touch card", () => {
    const rows = introSections(false, true).flatMap((section) => section.rows);
    expect(rows.find((r) => r.keys === "Key row")?.what).toContain("Enter");
  });
});
