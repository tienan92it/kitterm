import {
  LOCAL_FONT_ID,
  TERMINAL_FONTS,
  escapeCssFontFamily,
  type TerminalFontId,
} from "./fonts";
import { isTouchPrimary } from "./extra-keys";
import { isLocalFontAccessSupported, queryLocalFonts } from "./local-fonts";
import {
  BUTTON_OPACITY_STEP,
  FONT_SIZE_MAX,
  FONT_SIZE_MIN,
  type KittermSettings,
  type TabTitleSettings,
  clampButtonOpacity,
  clampFontSize,
} from "./settings-store";
import { TERMINAL_THEMES, type TerminalThemeId } from "./themes";

export type SettingsPanelCallbacks = {
  onThemeChange: (themeId: TerminalThemeId) => void;
  onFontChange: (fontId: TerminalFontId) => void;
  onLocalFontFamilyChange: (family: string) => void;
  onFontSizeChange: (fontSize: number) => void;
  /** Percent. Called only in the touch UI, the one that has the row. */
  onButtonOpacityChange: (buttonOpacity: number) => void;
  onTabTitleChange: (title: string) => void;
  onTabTitleShowFolderChange: (showFolder: boolean) => void;
  /** Copy a link to the focused pane's session, for observing elsewhere. */
  onCopySessionLink: () => void;
  onCopyWatchLink: () => void;
  /** Reopen the getting-started card. */
  onShowHelp: () => void;
  /** Lay the focused pane out as an editor, lazygit and a shell. */
  onEditorLayout: () => void;
  /** Open the `/edit` page at the focused pane's folder, in a new tab. */
  onEditPage: () => void;
};

/**
 * The opacity of the gear and the keyboard key. Only the touch UI draws them
 * over the output, so only its panel has the row.
 *
 * A text field, not a number field like the font size, because a number field
 * cannot show the percent sign. The label is not wrapped around the row: a
 * label activates the first control inside it, so a tap on the words would
 * press the minus button.
 */
const BUTTON_OPACITY_ROW = `
      <div class="settings-field">
        <label for="settings-opacity">Button opacity</label>
        <div class="settings-stepper">
          <button type="button" id="settings-opacity-dec" aria-label="Decrease button opacity">−</button>
          <input id="settings-opacity" type="text" inputmode="numeric" autocomplete="off" />
          <button type="button" id="settings-opacity-inc" aria-label="Increase button opacity">+</button>
        </div>
      </div>`;

export class SettingsPanel {
  private readonly root: HTMLElement;
  private readonly callbacks: SettingsPanelCallbacks;
  private readonly dialog: HTMLElement;
  private readonly backdrop: HTMLElement;
  private themeSelect: HTMLSelectElement | null = null;
  private fontSelect: HTMLSelectElement | null = null;
  private sizeInput: HTMLInputElement | null = null;
  /** Null on a desktop page, which has no such row. */
  private opacityInput: HTMLInputElement | null = null;
  private localSection: HTMLElement | null = null;
  private localSearch: HTMLInputElement | null = null;
  private localList: HTMLElement | null = null;
  private localManual: HTMLInputElement | null = null;
  private localStatus: HTMLElement | null = null;
  private tabTitleInput: HTMLInputElement | null = null;
  private tabTitleFolder: HTMLInputElement | null = null;
  private tabTitleNote: HTMLElement | null = null;
  /** Editing stays closed until the daemon confirms this client controls the
   * session; observers never get it. */
  private tabTitleEditable = false;
  private localFamilies: readonly string[] = [];
  private localFontFamily: string | null;
  /** Applied font id, as last confirmed by settings sync. */
  private currentFontId: TerminalFontId;
  /** True while the user is picking a local font that is not applied yet. */
  private browsingLocalFonts = false;
  private open = false;
  private gear: HTMLButtonElement | null = null;
  private loadingLocal = false;

  constructor(root: HTMLElement, initial: KittermSettings, callbacks: SettingsPanelCallbacks) {
    this.root = root;
    this.callbacks = callbacks;
    this.localFontFamily = initial.localFontFamily;
    this.currentFontId = initial.fontId;
    this.root.innerHTML = "";
    this.root.className = "settings-host";

    const gear = document.createElement("button");
    gear.type = "button";
    gear.className = "settings-gear";
    gear.setAttribute("aria-label", "Terminal settings");
    gear.setAttribute("aria-expanded", "false");
    gear.title = "Settings";
    gear.textContent = "⚙";
    gear.addEventListener("click", () => this.toggle());
    this.gear = gear;

    this.backdrop = document.createElement("div");
    this.backdrop.className = "settings-backdrop";
    this.backdrop.hidden = true;
    this.backdrop.addEventListener("click", () => this.close());

    this.dialog = document.createElement("div");
    this.dialog.className = "settings-dialog";
    this.dialog.hidden = true;
    this.dialog.setAttribute("role", "dialog");
    this.dialog.setAttribute("aria-label", "Terminal settings");
    // Focusable so `show()` can move focus into the dialog without landing on a
    // control. Not reachable by Tab: -1 keeps it out of the tab order.
    this.dialog.setAttribute("tabindex", "-1");
    this.dialog.innerHTML = `
      <div class="settings-header">
        <h2>Settings</h2>
        <button type="button" class="settings-close" aria-label="Close">✕</button>
      </div>
      <label class="settings-field">
        <span>Theme</span>
        <select id="settings-theme"></select>
      </label>
      <label class="settings-field">
        <span>Font</span>
        <select id="settings-font"></select>
      </label>
      <div id="settings-local-font" class="settings-local-font" hidden>
        <label class="settings-field">
          <span>System fonts</span>
          <input id="settings-local-search" type="search" placeholder="Search fonts…" autocomplete="off" />
        </label>
        <div id="settings-local-list" class="settings-local-list" role="listbox" aria-label="Installed fonts"></div>
        <label class="settings-field">
          <span>Or type a family name</span>
          <input id="settings-local-manual" type="text" placeholder="e.g. JetBrains Mono" autocomplete="off" />
        </label>
        <p id="settings-local-status" class="settings-local-status" hidden></p>
      </div>
      <label class="settings-field">
        <span>Font size</span>
        <div class="settings-stepper">
          <button type="button" id="settings-size-dec" aria-label="Decrease font size">−</button>
          <input id="settings-size" type="number" min="${FONT_SIZE_MIN}" max="${FONT_SIZE_MAX}" step="1" />
          <button type="button" id="settings-size-inc" aria-label="Increase font size">+</button>
        </div>
      </label>${isTouchPrimary() ? BUTTON_OPACITY_ROW : ""}
      <div class="settings-field">
        <label for="settings-tab-title">Tab title</label>
        <input id="settings-tab-title" type="text" placeholder="kitterm" autocomplete="off" spellcheck="false" />
        <label class="settings-check">
          <input id="settings-tab-title-folder" type="checkbox" />
          <span>Folder name</span>
        </label>
        <p id="settings-tab-title-note" class="settings-note" hidden>Only the session owner can rename this tab.</p>
      </div>
      <div class="settings-share">
        <button type="button" id="settings-share">⧉ Copy session link</button>
        <button type="button" id="settings-share-watch" title="Recipients can watch this session but never type or take control">👁 Copy watch-only link</button>
        <p class="settings-note">Opens the focused pane read-only for whoever you send it to.</p>
      </div>
      <div class="settings-share">
        <a class="settings-link" href="/sessions" target="_blank" rel="noopener" title="Every session, grouped by project, with what needs you first">▤ All sessions</a>
        <button type="button" id="settings-help">? Shortcuts &amp; gestures</button>
      </div>
      <div class="settings-share">
        <button type="button" id="settings-editor-layout" title="Split the focused pane into $EDITOR (micro), lazygit and a shell, all in its folder">⌸ Editor, lazygit and a shell</button>
        <button type="button" id="settings-edit-page" title="Open the /edit page at the focused pane's folder in a new tab (⌘⇧E on a Mac, Ctrl+Shift+Alt+P elsewhere)">▤ Open this folder in /edit</button>
      </div>
      <div class="settings-about" id="settings-about" hidden>
        <span id="settings-version"></span>
        <span id="settings-version-update" class="settings-about-update" hidden></span>
      </div>
    `;

    this.root.append(gear, this.backdrop, this.dialog);

    this.themeSelect = this.dialog.querySelector("#settings-theme");
    this.fontSelect = this.dialog.querySelector("#settings-font");
    this.sizeInput = this.dialog.querySelector("#settings-size");
    this.localSection = this.dialog.querySelector("#settings-local-font");
    this.localSearch = this.dialog.querySelector("#settings-local-search");
    this.localList = this.dialog.querySelector("#settings-local-list");
    this.localManual = this.dialog.querySelector("#settings-local-manual");
    this.localStatus = this.dialog.querySelector("#settings-local-status");
    this.tabTitleInput = this.dialog.querySelector("#settings-tab-title");
    this.tabTitleFolder = this.dialog.querySelector("#settings-tab-title-folder");
    this.tabTitleNote = this.dialog.querySelector("#settings-tab-title-note");

    void this.loadVersion();

    this.dialog
      .querySelector("#settings-share")
      ?.addEventListener("click", () => this.callbacks.onCopySessionLink());
    this.root
      .querySelector("#settings-share-watch")
      ?.addEventListener("click", () => this.callbacks.onCopyWatchLink());
    this.dialog.querySelector("#settings-help")?.addEventListener("click", () => {
      // Close first: the card is modal and would otherwise open behind the
      // panel that asked for it.
      this.close();
      this.callbacks.onShowHelp();
    });
    this.dialog.querySelector("#settings-editor-layout")?.addEventListener("click", () => {
      // Close first, so the new panes take the focus the panel held.
      this.close();
      this.callbacks.onEditorLayout();
    });
    this.dialog.querySelector("#settings-edit-page")?.addEventListener("click", () => {
      // Inside the click, so the browser lets the new tab open.
      this.close();
      this.callbacks.onEditPage();
    });

    if (this.tabTitleInput) {
      this.tabTitleInput.value = initial.tabTitle;
      // `input` (not `change`): the title tracks typing, like the live preview
      // the other settings give.
      this.tabTitleInput.addEventListener("input", () => {
        if (!this.tabTitleEditable) return;
        this.callbacks.onTabTitleChange(this.tabTitleInput!.value);
      });
    }

    if (this.tabTitleFolder) {
      this.tabTitleFolder.checked = initial.tabTitleShowFolder;
      this.tabTitleFolder.addEventListener("change", () => {
        if (!this.tabTitleEditable) return;
        this.callbacks.onTabTitleShowFolderChange(this.tabTitleFolder!.checked);
      });
    }

    this.setTabTitleEditable(false);

    if (this.themeSelect) {
      for (const theme of TERMINAL_THEMES) {
        const option = document.createElement("option");
        option.value = theme.id;
        option.textContent = theme.label;
        this.themeSelect.append(option);
      }
      this.themeSelect.value = initial.themeId;
      this.themeSelect.addEventListener("change", () => {
        this.callbacks.onThemeChange(this.themeSelect!.value as TerminalThemeId);
      });
    }

    if (this.fontSelect) {
      for (const font of TERMINAL_FONTS) {
        const option = document.createElement("option");
        option.value = font.id;
        option.textContent = font.label;
        this.fontSelect.append(option);
      }
      const localOption = document.createElement("option");
      localOption.value = LOCAL_FONT_ID;
      localOption.textContent = this.localFontLabel(initial.localFontFamily);
      this.fontSelect.append(localOption);

      this.fontSelect.value = initial.fontId;
      this.fontSelect.addEventListener("change", () => {
        const id = this.fontSelect!.value as TerminalFontId;
        if (id === LOCAL_FONT_ID) {
          this.showLocalSection(true);
          void this.ensureLocalFontsLoaded();
          if (this.localFontFamily) {
            this.callbacks.onFontChange(LOCAL_FONT_ID);
          } else {
            // Nothing applied yet — keep picker open across other setting changes.
            this.browsingLocalFonts = true;
          }
          return;
        }
        this.browsingLocalFonts = false;
        this.showLocalSection(false);
        this.callbacks.onFontChange(id);
      });
    }

    this.localSearch?.addEventListener("input", () => this.renderLocalList());
    this.localManual?.addEventListener("change", () => this.commitManualLocalFont());
    this.localManual?.addEventListener("keydown", (event) => {
      if (event.key === "Enter") {
        event.preventDefault();
        this.commitManualLocalFont();
      }
    });
    if (this.localManual && initial.localFontFamily) {
      this.localManual.value = initial.localFontFamily;
    }

    if (this.sizeInput) {
      this.sizeInput.value = String(initial.fontSize);
      this.sizeInput.addEventListener("change", () => this.commitFontSize());
      this.sizeInput.addEventListener("keydown", (event) => {
        if (event.key === "Enter") {
          event.preventDefault();
          this.commitFontSize();
        }
      });
    }

    this.dialog.querySelector("#settings-size-dec")?.addEventListener("click", () => {
      this.bumpFontSize(-1);
    });
    this.dialog.querySelector("#settings-size-inc")?.addEventListener("click", () => {
      this.bumpFontSize(1);
    });

    this.opacityInput = this.dialog.querySelector("#settings-opacity");
    if (this.opacityInput) {
      this.opacityInput.value = `${initial.buttonOpacity}%`;
      this.opacityInput.addEventListener("change", () => this.commitButtonOpacity(0));
      this.opacityInput.addEventListener("keydown", (event) => {
        if (event.key === "Enter") {
          event.preventDefault();
          this.commitButtonOpacity(0);
        }
      });
    }
    this.dialog.querySelector("#settings-opacity-dec")?.addEventListener("click", () => {
      this.commitButtonOpacity(-BUTTON_OPACITY_STEP);
    });
    this.dialog.querySelector("#settings-opacity-inc")?.addEventListener("click", () => {
      this.commitButtonOpacity(BUTTON_OPACITY_STEP);
    });
    this.dialog.querySelector(".settings-close")?.addEventListener("click", () => this.close());

    this.showLocalSection(initial.fontId === LOCAL_FONT_ID);

    document.addEventListener("keydown", this.onDocumentKeydown);
  }

  // The daemon reports the build that is actually answering, which after a
  // deferred `kitterm upgrade` is not the one on disk — the upgrade stages a new
  // build without stopping the daemon so live panes survive. That is why the
  // footer can say a restart is what applies it.
  private async loadVersion(): Promise<void> {
    const about = this.dialog.querySelector<HTMLElement>("#settings-about");
    const label = this.dialog.querySelector<HTMLElement>("#settings-version");
    const update = this.dialog.querySelector<HTMLElement>("#settings-version-update");
    if (!about || !label) return;
    try {
      const res = await fetch("/api/version", { headers: { accept: "application/json" } });
      if (!res.ok) return;
      const data = (await res.json()) as {
        running?: string;
        installed?: string;
        updatePending?: boolean;
      };
      if (!data.running) return;
      label.textContent = `kitterm ${data.running}`;
      if (update && data.updatePending === true && data.installed) {
        update.textContent = `${data.installed} is installed — restart kitterm to apply`;
        update.hidden = false;
      }
      about.hidden = false;
    } catch {
      // Decoration, not a setting: a failed probe leaves the footer out
      // entirely rather than putting an error in the settings dialog.
    }
  }

  dispose(): void {
    document.removeEventListener("keydown", this.onDocumentKeydown);
    this.root.innerHTML = "";
  }

  toggle(): void {
    if (this.open) this.close();
    else this.show();
  }

  show(): void {
    this.open = true;
    // Keeps the gear at full opacity while the panel is up, and tells screen
    // readers the button controls an expanded surface.
    this.gear?.setAttribute("aria-expanded", "true");
    this.backdrop.hidden = false;
    this.dialog.hidden = false;
    // The dialog itself, never the theme `select`. A phone opens a select's
    // native picker the moment it takes focus, so opening settings threw the
    // theme wheel over the panel every time. Focus still enters the dialog, so
    // Tab reaches the controls and a screen reader announces the surface.
    this.dialog.focus({ preventScroll: true });
    if (this.fontSelect?.value === LOCAL_FONT_ID) {
      void this.ensureLocalFontsLoaded();
    }
  }

  close(): void {
    this.open = false;
    this.gear?.setAttribute("aria-expanded", "false");
    this.backdrop.hidden = true;
    this.dialog.hidden = true;
    if (this.browsingLocalFonts) {
      // Nothing was applied — revert the select to the applied font.
      this.browsingLocalFonts = false;
      if (this.fontSelect) this.fontSelect.value = this.currentFontId;
      this.showLocalSection(this.currentFontId === LOCAL_FONT_ID);
    }
  }

  sync(settings: KittermSettings): void {
    this.localFontFamily = settings.localFontFamily;
    this.currentFontId = settings.fontId;
    if (settings.fontId === LOCAL_FONT_ID) this.browsingLocalFonts = false;
    if (this.themeSelect) this.themeSelect.value = settings.themeId;
    if (this.fontSelect) {
      this.updateLocalOptionLabel(settings.localFontFamily);
      if (!this.browsingLocalFonts) this.fontSelect.value = settings.fontId;
    }
    if (this.sizeInput) this.sizeInput.value = String(settings.fontSize);
    if (this.opacityInput) this.opacityInput.value = `${settings.buttonOpacity}%`;
    this.syncTabTitle(settings);
    if (this.localManual && settings.localFontFamily) {
      this.localManual.value = settings.localFontFamily;
    }
    this.showLocalSection(
      this.browsingLocalFonts || settings.fontId === LOCAL_FONT_ID,
    );
    this.renderLocalList();
  }

  /** Update just the tab-title controls. Used when a title arrives from
   * another tab, so mirroring does not rebuild the whole panel (`sync` also
   * re-renders the installed-font list). */
  syncTabTitle(settings: TabTitleSettings): void {
    if (
      this.tabTitleInput &&
      document.activeElement !== this.tabTitleInput &&
      this.tabTitleInput.value !== settings.tabTitle
    ) {
      this.tabTitleInput.value = settings.tabTitle;
    }
    if (this.tabTitleFolder) this.tabTitleFolder.checked = settings.tabTitleShowFolder;
  }

  /** Controllers may rename the tab; observers see the owner's title only. */
  setTabTitleEditable(editable: boolean): void {
    this.tabTitleEditable = editable;
    if (this.tabTitleInput) this.tabTitleInput.disabled = !editable;
    if (this.tabTitleFolder) this.tabTitleFolder.disabled = !editable;
    if (this.tabTitleNote) this.tabTitleNote.hidden = editable;
  }

  private readonly onDocumentKeydown = (event: KeyboardEvent): void => {
    if (event.key === "Escape" && this.open) {
      event.preventDefault();
      this.close();
    }
    // ⌘, / Ctrl+,
    if (
      event.key === "," &&
      (event.metaKey || event.ctrlKey) &&
      !event.altKey &&
      !event.shiftKey
    ) {
      event.preventDefault();
      this.toggle();
    }
  };

  private localFontLabel(family: string | null): string {
    return family?.trim() ? `Local: ${family.trim()}` : "Local font…";
  }

  private updateLocalOptionLabel(family: string | null): void {
    if (!this.fontSelect) return;
    const option = [...this.fontSelect.options].find((entry) => entry.value === LOCAL_FONT_ID);
    if (option) option.textContent = this.localFontLabel(family);
  }

  private showLocalSection(visible: boolean): void {
    if (this.localSection) this.localSection.hidden = !visible;
  }

  private setLocalStatus(message: string | null): void {
    if (!this.localStatus) return;
    if (!message) {
      this.localStatus.hidden = true;
      this.localStatus.textContent = "";
      return;
    }
    this.localStatus.hidden = false;
    this.localStatus.textContent = message;
  }

  private async ensureLocalFontsLoaded(): Promise<void> {
    if (this.loadingLocal) return;
    if (!isLocalFontAccessSupported()) {
      this.setLocalStatus(
        "This browser cannot list system fonts. Type a family name below (Chrome/Edge recommended).",
      );
      this.localFamilies = [];
      this.renderLocalList();
      return;
    }

    this.loadingLocal = true;
    this.setLocalStatus("Requesting access to system fonts…");
    try {
      const families = await queryLocalFonts();
      this.localFamilies = families;
      if (families.length === 0) {
        this.setLocalStatus(
          "No fonts returned (permission denied or empty). Type a family name below.",
        );
      } else {
        this.setLocalStatus(`${families.length} font families`);
      }
      this.renderLocalList();
    } finally {
      this.loadingLocal = false;
    }
  }

  private renderLocalList(): void {
    if (!this.localList) return;
    const query = (this.localSearch?.value ?? "").trim().toLowerCase();
    const filtered = query
      ? this.localFamilies.filter((family) => family.toLowerCase().includes(query))
      : this.localFamilies;

    this.localList.innerHTML = "";
    const limit = 80;
    for (const family of filtered.slice(0, limit)) {
      const button = document.createElement("button");
      button.type = "button";
      button.className = "settings-local-item";
      button.setAttribute("role", "option");
      button.textContent = family;
      button.style.fontFamily = `"${escapeCssFontFamily(family)}", monospace`;
      if (family === this.localFontFamily) {
        button.classList.add("is-selected");
        button.setAttribute("aria-selected", "true");
      }
      button.addEventListener("click", () => {
        this.pickLocalFamily(family);
      });
      this.localList.append(button);
    }
    if (filtered.length > limit) {
      const more = document.createElement("p");
      more.className = "settings-local-more";
      more.textContent = `Showing ${limit} of ${filtered.length} — refine search`;
      this.localList.append(more);
    }
  }

  private pickLocalFamily(family: string): void {
    const trimmed = family.trim();
    if (!trimmed) return;
    this.localFontFamily = trimmed;
    this.browsingLocalFonts = false;
    if (this.localManual) this.localManual.value = trimmed;
    this.updateLocalOptionLabel(trimmed);
    if (this.fontSelect) this.fontSelect.value = LOCAL_FONT_ID;
    this.callbacks.onLocalFontFamilyChange(trimmed);
    this.renderLocalList();
  }

  private commitManualLocalFont(): void {
    const value = this.localManual?.value ?? "";
    if (!value.trim()) return;
    this.pickLocalFamily(value);
  }

  private bumpFontSize(delta: number): void {
    const current = Number(this.sizeInput?.value ?? FONT_SIZE_MIN);
    const next = clampFontSize(current + delta);
    if (this.sizeInput) this.sizeInput.value = String(next);
    this.callbacks.onFontSizeChange(next);
  }

  private commitFontSize(): void {
    const next = clampFontSize(Number(this.sizeInput?.value));
    if (this.sizeInput) this.sizeInput.value = String(next);
    this.callbacks.onFontSizeChange(next);
  }

  /** Take what the field reads, move it by `delta`, and hand it on. */
  private commitButtonOpacity(delta: number): void {
    if (!this.opacityInput) return;
    const next = clampButtonOpacity(Number.parseFloat(this.opacityInput.value) + delta);
    this.opacityInput.value = `${next}%`;
    this.callbacks.onButtonOpacityChange(next);
  }
}
