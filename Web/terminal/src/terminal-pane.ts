import { FitAddon } from "@xterm/addon-fit";
import { SearchAddon } from "@xterm/addon-search";
import { UnicodeGraphemesAddon } from "@xterm/addon-unicode-graphemes";
import { WebLinksAddon } from "@xterm/addon-web-links";
import { WebglAddon } from "@xterm/addon-webgl";
import { Terminal, type IMarker } from "@xterm/xterm";
import "@xterm/xterm/css/xterm.css";

import {
  ENTER_KEY_CODE,
  KEYBOARD_MODIFIER_SHIFT_BIT,
  KITTY_KEYBOARD_SET_MODE_AND_NOT,
  KITTY_KEYBOARD_SET_MODE_OR,
  KITTY_KEYBOARD_SET_MODE_REPLACE,
  KittyFlagStack,
  buildKittyKeySequence,
  extractKeyboardModifiers,
} from "./kitty";
import { canReadClipboard, readClipboard, writeClipboard } from "./clipboard";
import { promptForPaste, type PastePromptHandle } from "./paste-prompt";
import type { FaviconState } from "./favicon";
import { decrqmReply, type KnownModes } from "./decrqm";
import { splitLineSuffix } from "./editor-link";
import { dragMayCarryFiles, insertionText, quoteForShell, readDrop, uploadDroppedFiles } from "./file-drop";
import { FilePicker } from "./file-picker";
import { OutputFlowControl } from "./flow-control";
import type { PreviewHandle, PreviewMeta } from "./file-preview";
import { previewModule } from "./preview-loader";
import { contentShiftPx, inputModeFor } from "./soft-keyboard";
import { parseOsc52 } from "./osc52";
import { PathLinks, type PathStat } from "./path-links";
import { queryString } from "./query";
import { resolveFontFamily } from "./fonts";
import { connectQuery, statPathsQuery } from "./terminal-pane-query";
import { isModifierKey, matchPaneCommand, type PaneCommand } from "./pane-keys";
import {
  MarkKind,
  parseOsc133,
  parseOsc633,
  type ParsedMark,
} from "./command-marks";
import {
  Osc99Assembler,
  parseOsc9,
  parseOsc777,
  type TerminalNotification,
} from "./notifications";
import { type KeySpec, keyBytes } from "./extra-keys";
import type { PaneId } from "./pane-layout";
import { ReplayGuard } from "./replay-guard";
import {
  SwipeAccumulator,
  swipeTarget,
  swipeToInput,
} from "./touch-scroll";
import {
  EDGE_AUTOSCROLL_MS,
  LONG_PRESS_MOVE_TOLERANCE_PX,
  LONG_PRESS_MS,
  edgeScrollDirection,
  selectionSpan,
  spanForWord,
  wordRangeAt,
  type BufferCell,
} from "./touch-select";
import { KittermSession, defaultWsUrl } from "./session";
import type { KittermSettings } from "./settings-store";
import { findThemeById } from "./themes";
import { cwdFromOsc1337, cwdFromOsc7, folderFromCwd } from "./title";

/** Longest OSC 1337 payload still plausibly shell integration; anything above
 * this is bulk data (inline images) we must not keep buffering for. */
const ITERM_OSC_PAYLOAD_LIMIT = 4096;

/** Prompt markers kept per pane for ⌘↑/⌘↓ navigation. */
const MAX_PROMPT_MARKERS = 200;
/** How long a fresh shell gets to mark its first prompt before the split's
 * command is typed as type-ahead instead. */
const INITIAL_COMMAND_FALLBACK_MS = 2500;

/**
 * One shell: an xterm instance, its WebSocket, and its reconnect state.
 *
 * A pane owns nothing global. `document.title`, the favicon, `window`
 * listeners, the settings panel, and layout persistence all belong to the app
 * shell, which a pane reaches only through {@link PaneHost}. That separation is
 * what makes several panes able to coexist in one page: registering any of
 * those per pane would multiply the work by the pane count.
 */
export interface PaneHost {
  /** Shared across every pane; the shell owns persistence. */
  readonly settings: KittermSettings;
  /** Connection state or exit changed — the shell re-aggregates the favicon. */
  paneStateChanged(pane: TerminalPane): void;
  /** Output arrived; the shell decides whether that means "unread". */
  paneOutput(pane: TerminalPane): void;
  /** A program in this pane asked for attention (OSC 9/777/99). */
  paneAttention(pane: TerminalPane, note: TerminalNotification): void;
  /** Persistent status for this pane (surfaced when it is focused). */
  paneStatus(pane: TerminalPane, message: string | null): void;
  /** Transient toast from any pane, shown immediately. */
  paneFlash(message: string, durationMs?: number): void;
  /** The daemon named this pane's session. */
  paneSessionId(pane: TerminalPane, id: string, replaced: boolean): void;
  /** The shell's cwd changed — drives the tab title while focused. */
  paneFolderChanged(pane: TerminalPane): void;
  /** The daemon named or renamed this pane's session (title frame). */
  paneServerNameChanged(pane: TerminalPane): void;
  /** Controller/observer resolved. */
  paneRoleChanged(pane: TerminalPane): void;
  /** A pane keybinding fired. */
  paneCommand(pane: TerminalPane, command: PaneCommand): void;
  /** The user clicked into this pane. */
  paneFocusRequested(pane: TerminalPane): void;
  /** ⌘F inside this pane. */
  paneSearchRequested(pane: TerminalPane): void;
  /** Whether the user currently wants the software keyboard on screen. Asked
   * on every focus, because focusing is what would otherwise raise it. */
  softKeyboardWanted(): boolean;
}

export type TerminalPaneOptions = {
  id: PaneId;
  container: HTMLElement;
  host: PaneHost;
  isMac: boolean;
  /** Reattach target; null spawns a fresh shell. */
  sessionId?: string | null;
  /** Where a fresh shell should start — also used when a reattach misses. */
  cwd?: string | null;
  /** Durable key selecting this pane's own history file on the daemon. */
  histKey?: string | null;
  /** Session profile name, sent as `?profile=`; on a fresh spawn the daemon
   * runs the profile's connect command as initial input. */
  profile?: string | null;
  /** `?cmd=N` — scroll to the N-th command once it is replayed. */
  commandScroll?: number | null;
  /** This pane came from a watch-only link (`?watch=1`). Enforcement is the
   * server's; this only hides the take-control affordance. */
  watchHint?: boolean;
  /** One line typed into the fresh shell when its socket first opens: the
   * editor or lazygit of a split this pane was made for. Typed once, never
   * persisted, so a reload reattaches without typing it again. */
  initialCommand?: string | null;
};

export class TerminalPane {
  readonly id: PaneId;
  private readonly terminal: Terminal;
  private readonly fitAddon: FitAddon;
  private readonly searchAddon: SearchAddon;
  private readonly session: KittermSession;
  private readonly kitty = new KittyFlagStack();
  private readonly host: PaneHost;
  private readonly isMac: boolean;
  private webglAddon: WebglAddon | null = null;
  private resizeObserver: ResizeObserver | null = null;
  private readonly flowControl = new OutputFlowControl({
    onPause: () => this.session.sendPause(),
    onResume: () => this.session.sendResume(),
  });
  private readonly replayGuard = new ReplayGuard();
  private readonly osc99 = new Osc99Assembler();
  /** Markers on prompt lines for ⌘↑/⌘↓ navigation. */
  private promptMarkers: IMarker[] = [];
  /** A `?cmd=N` deep link to scroll to once the command appears. */
  private pendingCommandScroll: number | null;
  private sessionIdValue: string | null;
  /** Start directory for a fresh shell; kept so a respawn lands in the same
   * place after the daemon forgets the session. */
  private cwd: string | null;
  /** Durable per-pane history key, sent to the daemon as `?hist=`. */
  private readonly histKeyValue: string | null;
  /** Session profile name, sent to the daemon as `?profile=`. */
  private readonly profileValue: string | null;
  private readOnlyValue = false;
  /** The current connection has received its role frame — distinguishes an
   * initial "you are an observer" from a live mid-session demotion. */
  private roleKnown = false;
  /** Overlay shown on read-only panes; clicking it requests control. */
  private takeControlBtn: HTMLButtonElement | null = null;
  /** Touch selection: the cell the long press landed on, which the drag
   * extends from. Non-null exactly while select mode is active. */
  private selectAnchor: BufferCell | null = null;
  /** Copy / Paste / Cancel bar, shown for the duration of select mode. */
  private selectionBar: HTMLElement | null = null;
  private longPressTimer: number | null = null;
  private edgeScrollTimer: number | null = null;
  /** Live drag state for the edge scroll, rewritten on every touchmove so the
   * repeating tick never acts on a stale direction or finger position. */
  private edgeScroll: {
    direction: number;
    clientX: number;
    clientY: number;
    rect: DOMRect;
  } | null = null;
  private pastePrompt: PastePromptHandle | null = null;
  /** Paths in output, confirmed against the daemon before they become links. */
  private pathLinks: PathLinks | null = null;
  /** A command owed to the shell at its first prompt; null once typed. */
  private initialCommand: string | null;
  /** The fallback for a shell that marks no prompt: typed this long after
   * the socket opens. */
  private initialCommandTimer: number | null = null;
  /** The program asked for SGR mouse reports (`CSI ? 1006 h`); off, a
   * wheel report takes the X10 form. Tracked here because xterm's `modes`
   * says whether the mouse is reported, not how. */
  private sgrMouse = false;
  /** Text a program copied (OSC 52) that the browser refused to take: the
   * bar that offers it for one tap. */
  private clipboardOffer: HTMLElement | null = null;
  private preview: PreviewHandle | null = null;
  private readonly watchHint: boolean;
  private folderValue: string | null = null;
  /** Server-side session name, from the daemon's title frame. */
  private serverNameValue: string | null = null;
  private reconnectTimer: number | null = null;
  private reconnectAttempt = 0;
  private lastConnectAt = 0;
  /** False until the first successful connect of this pane's lifetime.
   * A fresh pane has no terminal content, so reattach asks the daemon to
   * replay the recent tail (otherwise an idle shell shows a bare cursor). */
  private hasEverConnected = false;
  /** Absolute session-log offset of the next output byte this pane expects.
   * Counted on receive and re-anchored by each `logState` frame; sent back
   * as `?since=` so a reconnect replays exactly the missed bytes. */
  private outputBytes = 0;
  private connectionStateValue: FaviconState = "reconnecting";
  private disposed = false;
  private exitedValue = false;
  /** Coalesces a burst of ResizeObserver callbacks into one fit per frame. */
  private fitHandle: number | null = null;
  /** Something is animating this pane's box; hold the fit until it lands. */
  private fitHeld = false;
  /** A fit fell due while held, and is owed once the hold lifts. */
  private fitPending = false;
  /** The box's height at the last fit, which is the height the canvas is drawn
   * at. How far the box has moved since is how far the content has to move to
   * keep its bottom line in place. Read at the fit, not when a hold begins: by
   * then the box has already taken the first step of the slide. */
  private fittedBoxHeight = 0;

  private readonly containerEl: HTMLElement;
  private filePicker: FilePicker | null = null;

  constructor(options: TerminalPaneOptions) {
    this.id = options.id;
    this.containerEl = options.container;
    this.host = options.host;
    this.isMac = options.isMac;
    this.sessionIdValue = options.sessionId ?? null;
    this.cwd = options.cwd ?? null;
    this.histKeyValue = options.histKey ?? null;
    this.profileValue = options.profile ?? null;
    this.pendingCommandScroll = options.commandScroll ?? null;
    this.watchHint = options.watchHint ?? false;
    this.initialCommand = options.initialCommand ?? null;

    const settings = this.host.settings;
    const theme = findThemeById(settings.themeId);

    this.terminal = new Terminal({
      allowProposedApi: true,
      cursorBlink: true,
      fontFamily: resolveFontFamily(settings.fontId, settings.localFontFamily),
      fontSize: settings.fontSize,
      scrollback: 10_000,
      theme: theme.colors,
      macOptionIsMeta: true,
      rightClickSelectsWord: true,
    });

    this.fitAddon = new FitAddon();
    this.searchAddon = new SearchAddon();
    this.terminal.loadAddon(this.fitAddon);
    this.terminal.loadAddon(this.searchAddon);
    this.terminal.loadAddon(new UnicodeGraphemesAddon());
    // URLs in output become openable. `noopener` so the opened page cannot
    // reach back through `window.opener` — this one is handed a URL that
    // arrived as terminal output, from whatever the shell was running.
    this.terminal.loadAddon(
      new WebLinksAddon((event, uri) => {
        event.preventDefault();
        window.open(uri, "_blank", "noopener,noreferrer");
      }),
    );

    this.session = new KittermSession({
      onOpen: () => {
        this.hasEverConnected = true;
        this.roleKnown = false;
        this.reconnectAttempt = 0;
        this.clearReconnectTimer();
        this.flowControl.reset();
        this.host.paneStatus(this, null);
        this.setConnectionState("connected");
        this.scheduleFit();
        this.scheduleCommandScrollFallback();
        this.scheduleInitialCommand();
      },
      onFrame: (frame) => this.handleFrame(frame),
      onClose: (event) => this.handleDisconnect(event),
      onError: () => {
        // onClose follows and drives the reconnect; no separate handling.
      },
    });

    this.terminal.open(options.container);
    this.suppressAutofill();
    this.pathLinks = new PathLinks(this.terminal, {
      stat: (paths) => this.statPaths(paths),
      onOpen: (stat, text, inEditor) => this.openPath(stat, text, inEditor),
      cwd: () => this.cwd,
    });
    this.registerKittyHandlers();
    this.registerMouseEncodingHandlers();
    this.registerModeQueryHandlers();
    this.registerClipboardHandler();
    this.registerCwdHandlers();
    this.registerMarkHandlers();
    this.registerNotifyHandlers();
    this.wireInput();
    this.wireClipboard();
    this.wireTouch();
    this.wireFileDrop(options.container);
    this.wireResize(options.container);
    this.setConnectionState("reconnecting");
  }

  /**
   * Drag a file onto a pane and the path where it landed appears at the
   * cursor, ready to hand to whatever is running — usually a coding agent,
   * which takes context as paths. The same route serves a phone sharing a
   * screenshot, so a photo taken there reaches the machine the agent is on.
   *
   * Inserted through `paste()` so bracketed paste applies, and never with a
   * newline: dropping a file must not run anything.
   */
  private wireFileDrop(element: HTMLElement): void {
    let depth = 0;
    // A drag that started in this terminal is xterm moving its own selection.
    // Intercepting it would paste the selection back and interfere with how
    // xterm tracks the gesture, so those are left entirely alone.
    let internal = false;
    const clear = () => {
      depth = 0;
      element.classList.remove("is-drop-target");
    };
    element.addEventListener("dragstart", () => {
      internal = true;
    });
    element.addEventListener("dragend", () => {
      internal = false;
      clear();
    });

    // Always prevent, never conditionally: the default action for a dropped
    // file is to navigate to it, which loses the tab. Browsers also withhold
    // the drag payload until the drop, so a handler that waits until it can
    // see files has already let the default through.
    element.addEventListener("dragenter", (event) => {
      if (internal) return;
      event.preventDefault();
      depth += 1;
      if (dragMayCarryFiles(event.dataTransfer)) element.classList.add("is-drop-target");
    });
    element.addEventListener("dragover", (event) => {
      if (internal) return;
      event.preventDefault();
      if (event.dataTransfer) event.dataTransfer.dropEffect = "copy";
    });
    element.addEventListener("dragleave", () => {
      // Fires for children too, so only the outermost leave clears the hint.
      depth = Math.max(0, depth - 1);
      if (depth === 0) element.classList.remove("is-drop-target");
    });
    element.addEventListener("drop", (event) => {
      if (internal) {
        internal = false;
        return;
      }
      event.preventDefault();
      clear();
      const payload = readDrop(event.dataTransfer);
      if (payload.kind === "files") {
        void this.attachFiles(payload.files as readonly File[]);
      } else if (payload.kind === "text") {
        // Text dragged in from elsewhere behaves like a paste.
        this.focus();
        this.terminal.paste(payload.text);
      }
    });
  }

  /// Browse the machine this session runs on and insert a real path. Unlike a
  /// drop this copies nothing, so the agent reads and edits the actual file,
  /// and a folder works as well as a file.
  toggleFilePicker(): void {
    const picker = this.ensureFilePicker();
    // A second tap on the same control puts it away — on a phone the button
    // is the only way back, and reopening what is already open reads as broken.
    if (picker.isOpen) {
      picker.hide();
      return;
    }
    void picker.show(this.cwd);
  }

  /** Built on first use, by whichever reaches it first: the toolbar button or
   * a clicked directory in the output. */
  private ensureFilePicker(): FilePicker {
    if (!this.filePicker) {
      this.filePicker = new FilePicker({
        sessionId: () => this.sessionIdValue,
        insert: (paths) => {
          this.focus();
          this.terminal.paste(paths.map(quoteForShell).join(" ") + " ");
        },
        flash: (message) => this.host.paneFlash(message),
        cursorAnchor: () => this.cursorAnchor(),
        restoreFocus: () => this.focus(),
      });
      this.containerEl.append(this.filePicker.element);
    }
    return this.filePicker;
  }

  /// Where the terminal cursor is, in pane coordinates, so the picker can open
  /// where you are typing. Cell size is derived from the screen element rather
  /// than xterm internals, which are private and have moved between versions.
  private cursorAnchor(): { left: number; top: number; lineHeight: number } {
    const screen = this.containerEl.querySelector(".xterm-screen") as HTMLElement | null;
    const width = screen?.clientWidth ?? this.containerEl.clientWidth;
    const height = screen?.clientHeight ?? this.containerEl.clientHeight;
    const cellWidth = width / Math.max(1, this.terminal.cols);
    const lineHeight = height / Math.max(1, this.terminal.rows);
    const buffer = this.terminal.buffer.active;
    let offsetLeft = 0;
    let offsetTop = 0;
    if (screen) {
      const screenBox = screen.getBoundingClientRect();
      const paneBox = this.containerEl.getBoundingClientRect();
      offsetLeft = screenBox.left - paneBox.left;
      offsetTop = screenBox.top - paneBox.top;
    }
    return {
      left: offsetLeft + buffer.cursorX * cellWidth,
      top: offsetTop + (buffer.cursorY + 1) * lineHeight,
      lineHeight,
    };
  }

  /// Take files into this pane, from a drag or from the picker a touch device
  /// needs — phones have no drag and drop, and sharing a screenshot into a
  /// session is the whole point of reaching it from one.
  async attachFiles(files: readonly File[]): Promise<void> {
    const sessionId = this.sessionIdValue;
    if (!sessionId) {
      this.host.paneFlash("This pane has no session yet");
      return;
    }
    this.host.paneFlash(files.length === 1 ? `Adding ${files[0].name}…` : `Adding ${files.length} files…`);
    const { uploaded, errors } = await uploadDroppedFiles(sessionId, files);
    if (uploaded.length > 0) {
      // Focus first: a drop can land on an unfocused pane, and WebKit will not
      // deliver the paste to a terminal that is not focused.
      this.focus();
      this.terminal.paste(insertionText(uploaded));
    }
    if (errors.length > 0) {
      this.host.paneFlash(errors[0]);
    } else if (uploaded.length > 0) {
      this.host.paneFlash(
        uploaded.length === 1 ? `Added ${uploaded[0].name}` : `Added ${uploaded.length} files`,
      );
    }
  }

  // MARK: Accessors used by the shell

  get sessionId(): string | null {
    return this.sessionIdValue;
  }

  get lastCwd(): string | null {
    return this.cwd;
  }

  get histKey(): string | null {
    return this.histKeyValue;
  }

  get profile(): string | null {
    return this.profileValue;
  }

  get folder(): string | null {
    return this.folderValue;
  }

  get serverName(): string | null {
    return this.serverNameValue;
  }

  get readOnly(): boolean {
    return this.readOnlyValue;
  }

  get exited(): boolean {
    return this.exitedValue;
  }

  get connectionState(): FaviconState {
    return this.connectionStateValue;
  }

  focus(): void {
    // Before focusing, never after: a phone decides whether to raise the
    // keyboard at the moment the field takes focus, and does not look again
    // while it stays focused.
    this.applySoftKeyboard();
    this.terminal.focus();
  }

  /**
   * Put this pane's input field in the mode the user asked for.
   *
   * `inputmode="none"` is what lets a pane be focused and quiet: it still takes
   * hardware keys and still receives what the extra-keys row sends, and it
   * raises no software keyboard. Without it, focus and keyboard are the same
   * thing, and every tap on the terminal undoes a deliberate hide.
   *
   * Applied on every focus, because the focus is the only moment a phone reads
   * it.
   */
  applySoftKeyboard(): void {
    const input = this.terminal.textarea;
    if (!input) return;
    input.inputMode = inputModeFor(this.host.softKeyboardWanted() ? "shown" : "hidden");
  }

  /**
   * The second half of a toolbar-key press: set the mode, then take focus.
   *
   * Order matters and so does the caller's. A phone reads `inputmode` when a
   * field takes focus and never looks again while it stays focused, so raising
   * the keyboard needs a real unfocused-to-focused move inside the gesture —
   * which is why `releaseFocusForKeyboard` runs first, one event earlier. A
   * blur and a focus in the same task do not count as that move: the keyboard
   * simply does not come up, which is what happened on device.
   */
  setSoftKeyboard(shown: boolean): void {
    const input = this.terminal.textarea;
    if (!input) return;
    input.inputMode = inputModeFor(shown ? "shown" : "hidden");
    this.terminal.focus();
  }

  /**
   * The first half: let go of focus, so the focus that follows is a move.
   *
   * Nothing else changes here. If the press is abandoned — a finger that slides
   * off the key, a scroll — the mode is untouched and the next tap on the
   * terminal simply takes focus back the way it already would.
   */
  releaseFocusForKeyboard(): void {
    this.terminal.blur();
  }

  /** Deliver a key from the on-screen extra-keys row, respecting the app's
   * cursor-keys mode. Keeps the terminal focused; whether that shows a keyboard
   * is the toolbar key's business, not this one's. */
  sendExtraKey(spec: KeySpec): void {
    if (this.exitedValue || this.readOnlyValue) return;
    const field = this.terminal.textarea;
    if (spec.key === "Enter" && field) {
      this.pressEnter(field, spec);
    } else {
      const bytes = keyBytes(spec, this.terminal.modes.applicationCursorKeysMode);
      if (bytes) this.session.sendInput(bytes);
    }
    // Keep the terminal focused, so the row's next key still lands here.
    this.focus();
  }

  /**
   * Enter goes in as a key press on the terminal's own field, the way the soft
   * keyboard's Enter does, and not as bytes. An input method can still hold the
   * last word: xterm sends that word first for a key press, and bytes would
   * overtake it and run the line without it. The view also returns to the
   * prompt, as it does for typing.
   *
   * The release is needed too: xterm ignores some input while it believes a key
   * is down. `keyCode` is deprecated and is what xterm reads.
   */
  private pressEnter(field: HTMLTextAreaElement, spec: KeySpec): void {
    const init = {
      key: "Enter",
      code: "Enter",
      keyCode: ENTER_KEY_CODE,
      ctrlKey: spec.ctrl,
      altKey: spec.alt,
      cancelable: true,
    };
    field.dispatchEvent(new KeyboardEvent("keydown", init));
    field.dispatchEvent(new KeyboardEvent("keyup", init));
  }

  blur(): void {
    this.terminal.blur();
  }

  /** Start connecting. Separate from the constructor so the shell can stagger
   * a restored layout instead of opening N sockets in the same tick. */
  start(delayMs = 0): void {
    if (delayMs <= 0) {
      this.connect();
      return;
    }
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.disposed) this.connect();
    }, delayMs);
  }

  /** The read-only overlay: visible whenever this pane is an observer of a
   * live session, one tap/click away from taking over. Hidden on declared
   * watch-only links; for undeclared watch tokens (a named token navigating
   * from /sessions) the click simply never promotes, so tell the user. */
  private syncTakeControlButton(): void {
    if (this.readOnlyValue && !this.exitedValue && !this.disposed && !this.watchHint) {
      if (this.takeControlBtn) return;
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "take-control";
      btn.textContent = "Take control";
      btn.title = "Become the controller of this session";
      btn.addEventListener("click", (event) => {
        event.stopPropagation();
        this.session.sendRequestControl();
        // The daemon answers a granted takeover with a role frame almost
        // immediately; silence means this connection's token is watch-grade.
        window.setTimeout(() => {
          if (!this.disposed && this.readOnlyValue) {
            this.host.paneFlash("Still observing — this access is watch-only");
          }
        }, 1500);
      });
      this.containerEl.append(btn);
      this.takeControlBtn = btn;
    } else {
      this.takeControlBtn?.remove();
      this.takeControlBtn = null;
    }
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.clearReconnectTimer();
    this.pathLinks?.dispose();
    this.pathLinks = null;
    this.preview?.close();
    this.preview = null;
    this.cancelLongPress();
    this.stopEdgeScroll();
    this.selectionBar?.remove();
    this.selectionBar = null;
    this.pastePrompt?.close();
    this.pastePrompt = null;
    this.takeControlBtn?.remove();
    this.takeControlBtn = null;
    if (this.fitHandle !== null) cancelAnimationFrame(this.fitHandle);
    this.resizeObserver?.disconnect();
    this.releaseWebgl();
    this.session.close();
    this.terminal.dispose();
  }

  // MARK: Settings, applied by the shell to every pane

  applySettings(settings: KittermSettings): void {
    const theme = findThemeById(settings.themeId);
    this.terminal.options.theme = theme.colors;
    this.terminal.options.fontFamily = resolveFontFamily(
      settings.fontId,
      settings.localFontFamily,
    );
    this.terminal.options.fontSize = settings.fontSize;
    this.remeasureAndFit();
  }

  private remeasureAndFit(): void {
    try {
      this.webglAddon?.clearTextureAtlas();
    } catch {
      /* addon may already be disposed */
    }
    this.scheduleFit();
  }

  // MARK: WebGL, rationed by the shell

  attachWebgl(): boolean {
    if (this.webglAddon || this.disposed) return this.webglAddon !== null;
    try {
      const webgl = new WebglAddon();
      webgl.onContextLoss(() => {
        webgl.dispose();
        this.webglAddon = null;
      });
      this.terminal.loadAddon(webgl);
      this.webglAddon = webgl;
      return true;
    } catch {
      return false; // DOM renderer fallback
    }
  }

  releaseWebgl(): void {
    if (!this.webglAddon) return;
    try {
      this.webglAddon.dispose();
    } catch {
      /* already gone */
    }
    this.webglAddon = null;
  }

  // MARK: Search, driven by the shell's single search bar

  findNext(term: string): void {
    this.searchAddon.findNext(term, { caseSensitive: false });
  }

  findPrevious(term: string): void {
    this.searchAddon.findPrevious(term, { caseSensitive: false });
  }

  clearSearchDecorations(): void {
    this.searchAddon.clearDecorations();
  }

  // MARK: Connection

  private connect(): void {
    this.lastConnectAt = Date.now();
    const query = connectQuery({
      sessionId: this.sessionIdValue,
      hasEverConnected: this.hasEverConnected,
      outputBytes: this.outputBytes,
      // Sent alongside a session id on purpose: the daemon reattaches when the
      // session is alive and otherwise spawns here, so a pane restored after a
      // daemon restart comes back in the folder it was in.
      cwd: this.cwd,
      // Selects this pane's own history file so up-arrow survives a restart.
      histKey: this.histKeyValue,
      // Like cwd, sent alongside a session id: a reattach ignores it, and a
      // respawn after a daemon restart re-runs the profile's connect command.
      profile: this.profileValue,
    });
    this.session.connect(query ? `${defaultWsUrl()}?${query}` : defaultWsUrl());
  }

  /** Immediate retry on focus / visibility / network-online, driven by the
   * shell so one event does not fan out into N uncoordinated attempts. */
  reconnectNow(): void {
    if (this.disposed || this.exitedValue || this.session.ready) return;
    if (Date.now() - this.lastConnectAt < 500) return;
    this.clearReconnectTimer();
    this.reconnectAttempt = 0;
    this.host.paneStatus(this, "Reconnecting…");
    this.connect();
  }

  private handleDisconnect(event?: CloseEvent): void {
    if (this.disposed || this.exitedValue) return;
    // 1008 is the daemon saying why it refused (unknown profile, spawn
    // failure) — show the reason instead of a mute reconnect spinner.
    const refusal = event?.code === 1008 && event.reason ? event.reason : null;
    this.host.paneStatus(this, refusal ? `${refusal} — retrying…` : "Reconnecting…");
    this.setConnectionState("reconnecting");
    this.scheduleReconnect();
  }

  private scheduleReconnect(): void {
    if (this.reconnectTimer !== null) return;
    const delay = Math.min(10_000, 500 * 2 ** this.reconnectAttempt);
    this.reconnectAttempt += 1;
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.disposed && !this.exitedValue && !this.session.ready) {
        // A failed attempt fires onClose, which schedules the next retry.
        this.connect();
      }
    }, delay);
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer !== null) {
      window.clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  private setConnectionState(state: FaviconState): void {
    if (this.connectionStateValue === state) return;
    this.connectionStateValue = state;
    this.host.paneStateChanged(this);
  }

  // MARK: Sizing

  private wireResize(container: HTMLElement): void {
    this.resizeObserver = new ResizeObserver(() => this.scheduleFit());
    this.resizeObserver.observe(container);
  }

  /**
   * Hold the fit while something animates this pane's box, and take the one
   * fit that is owed when it lands.
   *
   * The software keyboard slides for about a third of a second and the viewport
   * reports a new height every frame of it. Following each one costs a WebGL
   * atlas rebuild and a resize on the wire, and the shell answers every SIGWINCH
   * by redrawing its prompt — measured at nine terminal sizes and 48 canvas
   * rebuilds for a single slide, which is what the flicker was.
   *
   * The box still moves the whole time. Only the fit waits, so the canvas is
   * briefly the wrong size behind chrome that is sliding over it anyway.
   */
  setFitHeld(held: boolean): void {
    if (this.fitHeld === held) return;
    this.fitHeld = held;
    if (held) return;
    if (!this.fitPending) {
      this.clearHoldShift();
      return;
    }
    // The shift stays until the fit replaces it, so no frame is drawn with the
    // old canvas back in the old place.
    this.fitPending = false;
    this.scheduleFit();
  }

  private boxHeight(): number {
    return this.terminal.element?.clientHeight ?? 0;
  }

  /**
   * The element the canvases live in.
   *
   * `.xterm` is fluid and follows the box on its own; `.xterm-screen` is sized
   * in whole cells by the last fit and does not. That is the one that hangs
   * below a shrinking box, and the one to move.
   */
  private screenEl(): HTMLElement | null {
    return this.terminal.element?.querySelector<HTMLElement>(".xterm-screen") ?? null;
  }

  /** Keep the bottom line where it is while the fit is held — see
   * `contentShiftPx`. A transform, so it costs no repaint. */
  private holdShift(): void {
    const el = this.screenEl();
    if (!el) return;
    const shift = contentShiftPx(this.boxHeight(), this.fittedBoxHeight);
    el.style.transform = shift === 0 ? "" : `translateY(${shift}px)`;
  }

  private clearHoldShift(): void {
    const el = this.screenEl();
    if (el?.style.transform) el.style.transform = "";
  }

  /** Coalesce to one fit per frame: a splitter drag can fire the observer for
   * every pane many times per frame, and each fit measures the DOM and puts a
   * resize on the wire. */
  scheduleFit(): void {
    if (this.disposed) return;
    if (this.fitHeld) {
      this.fitPending = true;
      this.holdShift();
      return;
    }
    if (this.fitHandle !== null) return;
    this.fitHandle = requestAnimationFrame(() => {
      this.fitHandle = null;
      this.fitAndResize();
    });
  }

  private fitAndResize(): void {
    // Observers render at the controller's size; never fight it locally.
    if (this.disposed || this.exitedValue || this.readOnlyValue) return;
    // The canvas is about to be the right size, so the compensation goes.
    this.clearHoldShift();
    try {
      this.fitAddon.fit();
    } catch {
      return;
    }
    this.fittedBoxHeight = this.boxHeight();
    const cols = this.terminal.cols;
    const rows = this.terminal.rows;
    if (cols > 0 && rows > 0 && this.session.ready) {
      this.session.sendResize(cols, rows);
    }
  }

  // MARK: Frames

  private handleFrame(frame: import("./protocol").ServerFrame): void {
    switch (frame.type) {
      case "output": {
        const bytes = frame.data.byteLength;
        this.outputBytes += bytes;
        this.flowControl.enqueue(bytes);
        const generation = this.replayGuard.generation;
        this.terminal.write(frame.data, () => {
          this.flowControl.dequeue(bytes);
          this.replayGuard.onParsed(bytes, generation);
        });
        this.host.paneOutput(this);
        previewModule.afterFirstOutput();
        break;
      }
      case "logState":
        if (frame.resync) {
          // Stale screen (pruned offset or tail replay): clear before the
          // replay parses. Resetting an already-empty terminal is harmless.
          this.terminal.reset();
          this.kitty.reset();
        }
        this.outputBytes = frame.offset;
        // Replayed bytes may contain device queries; swallow xterm's answers
        // to them until the whole replay window has parsed.
        this.replayGuard.arm(frame.replayLen);
        break;
      case "sessionId": {
        const replaced =
          this.sessionIdValue !== null && this.sessionIdValue !== frame.id;
        this.sessionIdValue = frame.id;
        this.host.paneSessionId(this, frame.id, replaced);
        if (replaced) {
          this.host.paneFlash("Previous shell ended — started a new shell");
        }
        break;
      }
      case "role": {
        const wasReadOnly = this.readOnlyValue;
        this.readOnlyValue = frame.role === "observer";
        this.host.paneRoleChanged(this);
        this.syncTakeControlButton();
        if (this.readOnlyValue) {
          this.host.paneStatus(this, "Observing — read-only");
          // A live demotion (not the initial role of this connection) means
          // another device took over — say so, don't just grey out.
          if (this.roleKnown && !wasReadOnly) {
            this.host.paneFlash("Another device took control");
          }
        } else {
          this.host.paneStatus(this, null);
          // Now the controller: assert this pane's size on the session.
          this.scheduleFit();
        }
        this.roleKnown = true;
        break;
      }
      case "resize":
        if (this.readOnlyValue && frame.cols > 0 && frame.rows > 0) {
          this.terminal.resize(frame.cols, frame.rows);
        }
        break;
      case "title": {
        // The session's server-side name (`POST/PATCH /api/sessions`). Empty
        // clears it — the daemon pushes "" when a name is removed. A custom
        // name typed in settings still wins; see the app's refreshTitle.
        const name = frame.title.trim();
        this.serverNameValue = name || null;
        this.host.paneServerNameChanged(this);
        break;
      }
      case "cwd":
        // Latest report wins, whatever the source. The daemon only re-sends
        // when the *local* process changes directory (ssh/docker never do),
        // while a remote shell with kitterm integration reports OSC 7 every
        // prompt — so the far end naturally out-reports the poll while you
        // are inside it, and the local shell takes back over when you exit.
        if (frame.cwd) this.setFolderFromCwd(frame.cwd);
        break;
      case "sessionMeta":
        if (frame.meta.cwd) this.setFolderFromCwd(frame.meta.cwd);
        break;
      case "exit":
        this.exitedValue = true;
        this.sessionIdValue = null;
        this.syncTakeControlButton();
        // The shell only surfaces this for the last pane; any other exiting
        // pane is closed and the message never shows.
        this.host.paneStatus(
          this,
          `Shell exited (${frame.code}) — reload for a new shell`,
        );
        this.setConnectionState("exited");
        this.session.close();
        this.host.paneStateChanged(this);
        break;
    }
  }

  /** Live folder source: the shell's own OSC sequences, already parsed by
   * xterm. The handlers return false so xterm's default handling is untouched,
   * and they fire about once per prompt — not per output chunk.
   *
   * OSC 7 is free: xterm buffers an OSC payload only while a handler is
   * registered for that id, and OSC 7 payloads are one path.
   *
   * OSC 1337 is not free. iTerm2 shares that id between shell integration
   * (`CurrentDir=`, tiny) and inline images (`File=`, megabytes), so keeping a
   * handler on it would make xterm accumulate every `imgcat`/matplotlib image
   * into a string just to discard it. We therefore drop the handler the first
   * time a payload is clearly not shell integration: the cost is bounded to
   * one sequence per page, and cwd tracking falls back to OSC 7 and the
   * daemon's attach-time cwd. */
  private registerCwdHandlers(): void {
    this.terminal.parser.registerOscHandler(7, (data) => {
      const cwd = cwdFromOsc7(data);
      if (cwd) this.setFolderFromCwd(cwd);
      return false;
    });

    const iterm = this.terminal.parser.registerOscHandler(1337, (data) => {
      const cwd = cwdFromOsc1337(data);
      if (cwd) {
        this.setFolderFromCwd(cwd);
      } else if (data.length > ITERM_OSC_PAYLOAD_LIMIT) {
        // An image (or similar bulk payload) — stop paying to buffer them.
        iterm.dispose();
      }
      return false;
    });
  }

  /** OSC 133/633 shell-integration marks: the emulator is the parser, the
   * daemon only indexes what we report. Registered for every pane so the
   * handlers also see replayed bytes, but only the controller reports. */
  private registerMarkHandlers(): void {
    this.terminal.parser.registerOscHandler(133, (data) => {
      this.handleParsedMark(parseOsc133(data));
      return false;
    });
    this.terminal.parser.registerOscHandler(633, (data) => {
      this.handleParsedMark(parseOsc633(data));
      return false;
    });
  }

  /** OSC 9 / 777 / 99 desktop notifications: parsed here, surfaced by the
   * shell. Suppressed during replay so a reconnect does not re-fire a
   * notification the user already saw. */
  private registerNotifyHandlers(): void {
    const surface = (note: TerminalNotification | null) => {
      if (note && !this.replayGuard.active) this.host.paneAttention(this, note);
    };
    this.terminal.parser.registerOscHandler(9, (data) => {
      surface(parseOsc9(data));
      return false;
    });
    this.terminal.parser.registerOscHandler(777, (data) => {
      surface(parseOsc777(data));
      return false;
    });
    this.terminal.parser.registerOscHandler(99, (data) => {
      surface(this.osc99.feed(data));
      return false;
    });
  }

  private handleParsedMark(parsed: ParsedMark | null): void {
    if (!parsed) return;
    // 633;E carries the command text, which only the daemon's index needs
    // now; this pane draws its markers from the semantic letters alone.
    if (parsed.type === "commandLine") return;
    // Purely local: observers and replayed bytes get markers and decorations
    // too, because none of this leaves the page.
    if (parsed.kind === MarkKind.promptStart) {
      this.addPromptMarker();
      // The shell is reading: the split's command goes in now, echoed once.
      this.typeInitialCommand();
    } else if (
      parsed.kind === MarkKind.commandEnd &&
      parsed.exit !== null &&
      parsed.exit !== 0
    ) {
      this.decorateFailedCommand(parsed.exit);
    }
  }

  /** Prompt lines, oldest first; markers dispose themselves as their lines
   * scroll out of the buffer. */
  private addPromptMarker(): void {
    const marker = this.terminal.registerMarker(0);
    if (!marker) return;
    this.promptMarkers = this.promptMarkers.filter((m) => !m.isDisposed);
    this.promptMarkers.push(marker);
    while (this.promptMarkers.length > MAX_PROMPT_MARKERS) {
      this.promptMarkers.shift()?.dispose();
    }
    // A `?cmd=N` deep link waits for the command to appear as its prompt is
    // replayed, then scrolls to it exactly.
    if (
      this.pendingCommandScroll !== null &&
      this.commandCount >= this.pendingCommandScroll
    ) {
      const target = this.pendingCommandScroll;
      this.pendingCommandScroll = null;
      this.scrollToCommand(target);
    }
  }

  /** Prompt markers still in the buffer, oldest first — one per command. */
  private get liveMarkers(): IMarker[] {
    return this.promptMarkers.filter((m) => !m.isDisposed);
  }

  /** Number of commands currently addressable in this pane's buffer. */
  get commandCount(): number {
    return this.liveMarkers.length;
  }

  /** A shareable link to command `index` (1-based) in this session. */
  commandLink(index: number): string | null {
    if (!this.sessionIdValue) return null;
    return `${location.origin}/?session=${encodeURIComponent(this.sessionIdValue)}&cmd=${index}`;
  }

  /** If a `?cmd=N` link asked for more commands than the replay produced,
   * scroll to the last one as a best effort once output has settled. */
  private scheduleCommandScrollFallback(): void {
    if (this.pendingCommandScroll === null) return;
    window.setTimeout(() => {
      if (this.pendingCommandScroll === null || this.disposed) return;
      const target = this.pendingCommandScroll;
      this.pendingCommandScroll = null;
      if (this.commandCount > 0) this.scrollToCommand(target);
    }, 1500);
  }

  /** Scroll to command `index` (1-based) and flash its prompt line. Indexing
   * is buffer-relative, so a link can outrun this pane's retained commands;
   * when that happens we land on the nearest one but say so, rather than
   * highlight the wrong line with confidence. */
  scrollToCommand(index: number): void {
    const markers = this.liveMarkers;
    const clamped = Math.min(index, markers.length);
    const marker = markers[clamped - 1];
    if (!marker) return;
    if (clamped !== index) {
      this.host.paneFlash("Linked command not in scrollback — showing nearest");
    }
    this.terminal.scrollToLine(marker.line);
    const decoration = this.terminal.registerDecoration({ marker });
    decoration?.onRender((element) => {
      element.classList.add("kitterm-cmd-target");
    });
    // The highlight is a cue, not a permanent mark.
    window.setTimeout(() => decoration?.dispose(), 2000);
  }

  /** ⌘↑ / ⌘↓ — scroll to the previous / next prompt line. */
  jumpToPrompt(direction: -1 | 1): void {
    const viewportTop = this.terminal.buffer.active.viewportY;
    const lines = this.promptMarkers
      .filter((m) => !m.isDisposed)
      .map((m) => m.line)
      .sort((a, b) => a - b);
    const target =
      direction === -1
        ? [...lines].reverse().find((line) => line < viewportTop)
        : lines.find((line) => line > viewportTop);
    if (target !== undefined) {
      this.terminal.scrollToLine(target);
    } else if (direction === 1) {
      this.terminal.scrollToBottom();
    }
  }

  /** A red dot on the failed command's prompt line; clicking it copies a
   * shareable link to that command. */
  private decorateFailedCommand(exit: number): void {
    const markers = this.liveMarkers;
    const marker = markers[markers.length - 1];
    if (!marker) return;
    const index = markers.length; // this command's 1-based position
    const decoration = this.terminal.registerDecoration({ marker });
    decoration?.onRender((element) => {
      element.classList.add("kitterm-cmd-failed");
      element.title = `exit ${exit} — click to copy a link to this command`;
      element.style.cursor = "pointer";
      element.onclick = (event) => {
        event.stopPropagation();
        this.copyCommandLink(index);
      };
    });
  }

  private copyCommandLink(index: number): void {
    const link = this.commandLink(index);
    if (!link) return;
    // Synchronous in the click handler so Safari's user-activation check holds.
    void writeClipboard(link).then((copied) => {
      // Show the link on failure rather than claiming success: it is short
      // enough to read, and a silent no-op is what this used to do.
      if (copied) this.host.paneFlash("Command link copied");
      else this.host.paneFlash(link, 8000);
    });
  }

  private setFolderFromCwd(cwd: string): void {
    this.cwd = cwd;
    const folder = folderFromCwd(cwd);
    if (folder === this.folderValue) return;
    this.folderValue = folder;
    this.host.paneFolderChanged(this);
  }

  private registerKittyHandlers(): void {
    this.terminal.parser.registerCsiHandler({ prefix: ">", final: "u" }, (params) => {
      const first = params[0];
      const flags = typeof first === "number" ? first : 1;
      this.kitty.push(flags);
      return true;
    });
    this.terminal.parser.registerCsiHandler({ prefix: "<", final: "u" }, (params) => {
      const first = params[0];
      const count = typeof first === "number" && first > 0 ? first : 1;
      this.kitty.pop(count);
      return true;
    });
    this.terminal.parser.registerCsiHandler({ prefix: "=", final: "u" }, (params) => {
      const first = params[0];
      const second = params[1];
      if (typeof first !== "number") return true;
      const mode =
        typeof second === "number" && second > 0 ? second : KITTY_KEYBOARD_SET_MODE_REPLACE;
      if (
        mode === KITTY_KEYBOARD_SET_MODE_REPLACE ||
        mode === KITTY_KEYBOARD_SET_MODE_OR ||
        mode === KITTY_KEYBOARD_SET_MODE_AND_NOT
      ) {
        this.kitty.set(first, mode);
      }
      return true;
    });
  }

  /**
   * DECRQM, answered here because xterm.js 6.0.0's own answer throws in the
   * bundle (`i is not defined` in `requestMode`, measured 2026-10-18 on this
   * build and on main's) and the parser's write loop ends with it: lazygit
   * asks about four modes before its first frame, so the pane froze on the
   * shell's last line. The reply goes through `Terminal.input`, so the pane's
   * `onData` policy (the replay guard, read-only) applies as to any reply.
   * `decrqm.ts` holds the table.
   */
  private registerModeQueryHandlers(): void {
    const answer = (params: (number | number[])[], isPrivate: boolean): boolean => {
      this.terminal.input(decrqmReply(params, isPrivate, this.knownModes()), false);
      return true;
    };
    this.terminal.parser.registerCsiHandler({ intermediates: "$", final: "p" }, (params) =>
      answer(params, false),
    );
    this.terminal.parser.registerCsiHandler(
      { prefix: "?", intermediates: "$", final: "p" },
      (params) => answer(params, true),
    );
  }

  /** The terminal's modes as the public API and this pane's tracking know them. */
  private knownModes(): KnownModes {
    const modes = this.terminal.modes;
    return {
      applicationCursorKeys: modes.applicationCursorKeysMode,
      applicationKeypad: modes.applicationKeypadMode,
      bracketedPaste: modes.bracketedPasteMode,
      insert: modes.insertMode,
      mouseTracking: modes.mouseTrackingMode,
      origin: modes.originMode,
      reverseWraparound: modes.reverseWraparoundMode,
      sendFocus: modes.sendFocusMode,
      wraparound: modes.wraparoundMode,
      alternateScreen: this.terminal.buffer.active.type === "alternate",
      sgrMouse: this.sgrMouse,
      cursorBlink: this.terminal.options.cursorBlink === true,
    };
  }

  /** DECSET / DECRST 1006: whether the program wants SGR mouse reports. The
   * handlers return false so xterm keeps its own mode tracking. */
  private registerMouseEncodingHandlers(): void {
    const names = (params: (number | number[])[]): boolean =>
      params.some((param) => (typeof param === "number" ? param === 1006 : param.includes(1006)));
    this.terminal.parser.registerCsiHandler({ prefix: "?", final: "h" }, (params) => {
      if (names(params)) this.sgrMouse = true;
      return false;
    });
    this.terminal.parser.registerCsiHandler({ prefix: "?", final: "l" }, (params) => {
      if (names(params)) this.sgrMouse = false;
      return false;
    });
  }

  /**
   * OSC 52, write only: a program's copy lands on this device's clipboard.
   *
   * micro, lazygit and tmux write it; without this a copy on a phone over
   * `--lan` went to the Mac's clipboard through `pbcopy`, or nowhere. A read
   * (`?`) is refused with no answer, and the handler returns true so xterm
   * answers nothing either. Replayed bytes are skipped: a reconnect must not
   * copy again what the program copied before the gap.
   *
   * The browser refuses the write when the page is not focused, on a plain
   * HTTP origin, or on Safari, which wants a user gesture for every write.
   * The text is then kept and offered on a bar whose one tap copies it inside
   * the gesture, so a refused write is never a silent loss.
   */
  private registerClipboardHandler(): void {
    this.terminal.parser.registerOscHandler(52, (data) => {
      const verdict = parseOsc52(data);
      if (verdict.kind !== "write" || this.replayGuard.active || this.disposed) return true;
      void writeClipboard(verdict.text).then((copied) => {
        if (this.disposed) return;
        if (copied) this.host.paneFlash("Copied from the terminal");
        else this.showClipboardOffer(verdict.text);
      });
      return true;
    });
  }

  /** The bar for a copy the browser refused: the same shape as the selection
   * bar, with the one button that writes inside the tap. */
  private showClipboardOffer(text: string): void {
    this.clipboardOffer?.remove();
    const bar = document.createElement("div");
    bar.className = "selection-bar clipboard-offer";
    bar.setAttribute("role", "toolbar");
    bar.setAttribute("aria-label", "Copied from the terminal");
    const label = document.createElement("span");
    label.className = "clipboard-offer-label";
    label.textContent = "Copied from the terminal — tap to copy";
    const dismiss = (): void => {
      bar.remove();
      if (this.clipboardOffer === bar) this.clipboardOffer = null;
    };
    const copy = document.createElement("button");
    copy.type = "button";
    copy.className = "selection-action";
    copy.textContent = "Copy";
    copy.addEventListener("click", (event) => {
      event.preventDefault();
      // Synchronous in the gesture: Safari's user-activation check holds here.
      void writeClipboard(text).then((copied) => {
        this.host.paneFlash(copied ? "Copied" : "Copy failed — clipboard unavailable");
      });
      dismiss();
      this.focus();
    });
    const close = document.createElement("button");
    close.type = "button";
    close.className = "selection-action";
    close.textContent = "✕";
    close.setAttribute("aria-label", "Dismiss");
    close.addEventListener("click", (event) => {
      event.preventDefault();
      dismiss();
      this.focus();
    });
    bar.append(label, copy, close);
    this.containerEl.append(bar);
    this.clipboardOffer = bar;
  }

  /**
   * The split's command is typed at the shell's first prompt mark (OSC 133
   * A), so the shell echoes it once. Typed before the prompt, the tty echoes
   * the bytes as they land and the shell's line editor prints them again, so
   * the pane opened on the same line twice. A shell with no integration marks
   * no prompt; for it the command goes in a moment after the socket opens and
   * waits in the tty, the way the daemon's own profile command does.
   */
  private scheduleInitialCommand(): void {
    if (this.initialCommand === null || this.initialCommandTimer !== null) return;
    this.initialCommandTimer = window.setTimeout(() => {
      this.initialCommandTimer = null;
      this.typeInitialCommand();
    }, INITIAL_COMMAND_FALLBACK_MS);
  }

  private typeInitialCommand(): void {
    const command = this.initialCommand;
    if (command === null) return;
    this.initialCommand = null;
    if (this.initialCommandTimer !== null) {
      window.clearTimeout(this.initialCommandTimer);
      this.initialCommandTimer = null;
    }
    if (this.disposed || this.exitedValue || this.readOnlyValue || !this.session.ready) return;
    this.session.sendInput(`${command}\n`);
  }

  private wireInput(): void {
    this.terminal.onData((data) => {
      if (this.replayGuard.shouldDrop(data)) return;
      if (!this.exitedValue && !this.readOnlyValue) {
        this.session.sendInput(data);
      }
    });

    this.terminal.attachCustomKeyEventHandler((event) => {
      if (event.type !== "keydown") {
        return true;
      }

      // Typing means the user is done choosing text. Escape only dismisses;
      // anything else dismisses and still reaches the shell, so a keyboard
      // never has to fight the bar. Copy is exempt — it is the whole point of
      // having made a selection — and so is a bare modifier, because a chord
      // arrives as two keydowns and the ⌘ of ⌘C would otherwise clear the
      // selection before its `c` ever got here.
      if (this.selectAnchor && !isModifierKey(event) && !this.isCopyChord(event)) {
        this.endSelection();
        if (event.key === "Escape") {
          event.preventDefault();
          return false;
        }
      }

      // Pane chords first — matchPaneCommand only matches combinations no
      // terminal application can receive, so this cannot swallow a shell key.
      const command = matchPaneCommand(event, this.isMac);
      if (command) {
        event.preventDefault();
        this.host.paneCommand(this, command);
        return false;
      }

      // ⌘↑ / ⌘↓ — jump between prompt lines (needs shell-integration marks;
      // without any markers ⌘↓ still snaps to the bottom). macOS only: the
      // non-mac Ctrl+Shift+arrows are taken by pane navigation.
      if (
        this.isMac &&
        event.metaKey &&
        !event.altKey &&
        !event.ctrlKey &&
        !event.shiftKey &&
        (event.key === "ArrowUp" || event.key === "ArrowDown")
      ) {
        event.preventDefault();
        this.jumpToPrompt(event.key === "ArrowUp" ? -1 : 1);
        return false;
      }

      const key = event.key.toLowerCase();

      // Ctrl+C → always send ETX (\x03) ourselves. Returning true and relying on
      // xterm is unreliable when a selection exists or the browser/OS interferes;
      // explicit send matches a real terminal's SIGINT path (verified via WS).
      // Copy remains ⌘C / Ctrl+Shift+C only — never bare Ctrl+C.
      if (
        event.ctrlKey &&
        !event.metaKey &&
        !event.altKey &&
        !event.shiftKey &&
        (key === "c" || event.code === "KeyC")
      ) {
        event.preventDefault();
        this.terminal.clearSelection();
        if (!this.exitedValue && !this.readOnlyValue) {
          this.session.sendInput("\x03");
        }
        return false;
      }

      // Find: ⌘F on macOS, Ctrl+Shift+F elsewhere (avoid stealing Ctrl+F from apps).
      const isFind =
        (event.metaKey && !event.ctrlKey && !event.shiftKey && key === "f") ||
        (event.ctrlKey && event.shiftKey && !event.metaKey && key === "f");
      if (isFind) {
        event.preventDefault();
        this.host.paneSearchRequested(this);
        return false;
      }

      if (this.isCopyChord(event)) {
        const selection = this.terminal.getSelection();
        if (selection) {
          event.preventDefault();
          void writeClipboard(selection).then((copied) => {
            if (!copied) this.host.paneFlash("Copy failed — clipboard unavailable");
          });
          // A touch selection is finished by copying it, the same as tapping
          // Copy on the bar. Leaving select mode on would strand the bar over
          // an iPad's screen and keep swallowing touchmove, so the pane could
          // not be scrolled. A mouse selection has no anchor and is left alone:
          // a desktop terminal keeps its highlight after a copy.
          if (this.selectAnchor) this.endSelection();
          return false;
        }
      }

      // Paste (⌘V / Ctrl+V / Ctrl+Shift+V) is deliberately NOT intercepted:
      // the native paste event reaches xterm's textarea, which applies
      // bracketed paste (mode 2004) and newline normalization. Reading the
      // clipboard here and calling sendInput would bypass both, making
      // multi-line pastes execute line by line.

      if (event.key !== "Enter") {
        return true;
      }
      const modifierBits = extractKeyboardModifiers(event);
      if (modifierBits !== 0 && this.kitty.disambiguateActive) {
        event.preventDefault();
        this.session.sendInput(buildKittyKeySequence(ENTER_KEY_CODE, modifierBits));
        return false;
      }
      if (modifierBits === KEYBOARD_MODIFIER_SHIFT_BIT) {
        event.preventDefault();
        this.session.sendInput("\n");
        return false;
      }
      return true;
    });
  }

  /** Alt-screen-aware touch scrolling: on the normal screen xterm scrolls the
   * scrollback (default); on the alternate screen a swipe becomes the input
   * the app wants — mouse-wheel events or arrow keys — so vim/less/htop are
   * usable with a finger. */
  private wireTouch(): void {
    const element = this.terminal.element;
    if (!element) return;

    let lastY: number | null = null;
    let accumulator: SwipeAccumulator | null = null;
    let rect: DOMRect | null = null;
    // Where the finger went down, so a long press can tell "held still" from
    // "started scrolling".
    let pressOrigin: { x: number; y: number } | null = null;

    element.addEventListener(
      "touchstart",
      (event) => {
        // Only when this pane is not already focused. Asking again re-runs the
        // renderer handover and re-focuses the textarea, and a soft keyboard
        // answers that churn by flickering shut and open on every tap.
        if (document.activeElement !== this.terminal.textarea) {
          this.host.paneFocusRequested(this);
        }
        this.cancelLongPress();
        if (event.touches.length !== 1) {
          lastY = null;
          pressOrigin = null;
          return;
        }
        lastY = event.touches[0].clientY;
        // Cache geometry for the gesture: cell height drives the step size,
        // and the rect maps the finger to a cell for mouse-wheel reporting.
        rect = element.getBoundingClientRect();
        const rowHeight =
          rect.height > 0 && this.terminal.rows > 0 ? rect.height / this.terminal.rows : 18;
        accumulator = new SwipeAccumulator(rowHeight);

        const touch = event.touches[0];
        pressOrigin = { x: touch.clientX, y: touch.clientY };
        // Already selecting: this touch adjusts the selection rather than
        // starting a new one, so no timer — the drag takes effect at once.
        if (this.selectAnchor) return;
        const { clientX, clientY } = touch;
        const geometry = rect;
        this.longPressTimer = window.setTimeout(() => {
          this.longPressTimer = null;
          this.beginSelection(clientX, clientY, geometry);
        }, LONG_PRESS_MS);
      },
      { passive: true },
    );

    element.addEventListener(
      "touchmove",
      (event) => {
        if (lastY === null || accumulator === null || rect === null || event.touches.length !== 1) {
          return;
        }
        const touch = event.touches[0];

        // A press that travels was a scroll all along.
        if (this.longPressTimer !== null && pressOrigin) {
          const travelled = Math.hypot(
            touch.clientX - pressOrigin.x,
            touch.clientY - pressOrigin.y,
          );
          if (travelled > LONG_PRESS_MOVE_TOLERANCE_PX) this.cancelLongPress();
        }

        // Select mode owns the gesture outright: no scrolling, no input, and
        // no swipe translation until the user is done choosing text.
        if (this.selectAnchor) {
          event.preventDefault();
          this.extendSelection(touch.clientX, touch.clientY, rect);
          return;
        }

        // Track continuously — feed() is down-positive: moving the finger down
        // increases clientY. Kept fresh even on the scrollback path, so a
        // mid-gesture switch to the alt screen doesn't jump from a stale delta.
        const deltaY = touch.clientY - lastY;
        lastY = touch.clientY;

        const target = swipeTarget(
          this.terminal.buffer.active.type === "alternate",
          this.terminal.modes.mouseTrackingMode !== "none",
        );
        // Let xterm handle scrollback on the normal screen.
        if (target === "scrollback") return;

        const steps = accumulator.feed(deltaY);
        // We own this gesture now — stop xterm from also scrolling.
        event.preventDefault();
        if (steps === 0 || this.exitedValue || this.readOnlyValue) return;

        const input = swipeToInput(
          target,
          steps,
          this.cellAt(touch.clientX, touch.clientY, rect),
          this.terminal.modes.applicationCursorKeysMode,
          this.sgrMouse ? "sgr" : "x10",
        );
        if (input) this.session.sendInput(input);
      },
      // Not passive: we call preventDefault on the alt screen.
      { passive: false },
    );

    const end = () => {
      lastY = null;
      accumulator = null;
      rect = null;
      pressOrigin = null;
      this.cancelLongPress();
      // The selection outlives the finger — the action bar is the next step.
      this.stopEdgeScroll();
    };
    element.addEventListener("touchend", end, { passive: true });
    element.addEventListener("touchcancel", end, { passive: true });
  }

  /**
   * Tell the browser this field wants no help.
   *
   * iOS puts an accessory bar above the keyboard for any focused text field.
   * In Safari it carries AutoFill entries — password, payment card, contact —
   * which a shell can never want, and which Safari offers because xterm's input
   * is an ordinary `textarea` and nothing says otherwise. `autocomplete="off"`
   * is the signal that removes them.
   *
   * xterm already sets `autocorrect`, `autocapitalize` and `spellcheck`, but
   * not this one, and it owns the element, so we add it after `open()`.
   *
   * The bar itself and its dismiss button are not ours to remove: iOS builds
   * that view for web content and exposes no way to refuse it.
   */
  private suppressAutofill(): void {
    const input = this.terminal.textarea;
    if (!input) return;
    input.setAttribute("autocomplete", "off");
  }

  /**
   * Ask the daemon which of these paths name anything.
   *
   * Repeated `path=` rather than one delimited value: a path may contain any
   * byte but NUL, so no separator is safe. The session id goes along so a
   * relative path resolves against *this* shell's directory.
   */
  private async statPaths(paths: readonly string[]): Promise<Map<string, PathStat>> {
    const response = await fetch(`/api/files/stat?${statPathsQuery(paths, this.sessionIdValue)}`, {
      credentials: "same-origin",
    });
    if (!response.ok) throw new Error(`stat failed: ${response.status}`);
    const body = (await response.json()) as {
      paths?: { path: string; exists: boolean; dir?: boolean; resolved?: string }[];
    };
    const answers = new Map<string, PathStat>();
    for (const entry of body.paths ?? []) {
      answers.set(entry.path, {
        exists: entry.exists,
        dir: entry.dir === true,
        resolved: entry.resolved ?? "",
      });
    }
    return answers;
  }

  /** A confirmed path was clicked: a directory opens the browser there, a file
   * opens a preview, or the editor when the modifier was held. */
  private openPath(stat: PathStat, text: string, inEditor: boolean): void {
    const at = splitLineSuffix(text);
    if (stat.dir) {
      void this.ensureFilePicker().show(stat.resolved || at.path);
      return;
    }
    if (inEditor) {
      this.openInEditor(stat.resolved || at.path, at.line);
      return;
    }
    void this.previewFile(stat.resolved || at.path, at.line);
  }

  /** Open `path` in the editor: a split beside this pane whose shell types
   * `$EDITOR` at the path. The app owns the tree, so it makes the split. */
  private openInEditor(path: string, line?: number): void {
    this.host.paneCommand(this, { type: "open-editor", path, line });
  }

  /**
   * Fetch a file and show it.
   *
   * The kind comes from the daemon's own header rather than from the bytes:
   * it decided what was safe to render, and a second guess here is how the two
   * come to disagree.
   */
  private async previewFile(path: string, line?: number): Promise<void> {
    // The module is here already on a page that was idle once; a use before
    // that starts the load now, beside the fetch.
    const loading = previewModule.use();
    let response: Response;
    try {
      response = await fetch(this.fileContentUrl(path), {
        credentials: "same-origin",
      });
    } catch {
      this.host.paneFlash("Could not reach the daemon");
      return;
    }
    if (!response.ok) {
      this.host.paneFlash("Could not read that file");
      return;
    }
    const meta: PreviewMeta = {
      kind: (response.headers.get("X-Kitterm-Kind") as PreviewMeta["kind"]) || "binary",
      totalBytes: Number(response.headers.get("X-Kitterm-Total-Bytes") ?? "0"),
      truncated: response.headers.get("X-Kitterm-Truncated") === "1",
      filename: path.slice(path.lastIndexOf("/") + 1) || path,
    };
    const body = await response.blob();
    let module: Awaited<typeof loading>;
    try {
      module = await loading;
    } catch {
      // The chunk did not load: an old page after an upgrade, or the
      // network. The terminal is not affected, and the next use asks again.
      this.host.paneFlash("Could not load the preview");
      return;
    }
    if (this.disposed) return;
    this.preview?.close();
    this.preview = module.showPreview(
      this.containerEl,
      meta,
      body,
      () => {
        this.preview = null;
        this.focus();
      },
      // The overlay reaches a linked `.md` file and an image through the
      // same session, so a relative path inside the file resolves where the
      // shell would resolve it.
      {
        path,
        contentUrl: (linked) => this.fileContentUrl(linked),
        // A linked `.md` file shown in place keeps the first file's line; the
        // editor opens that file at its top when the path differs.
        onOpenInEditor: (shown) => this.openInEditor(shown, shown === path ? line : undefined),
        sessionId: this.sessionIdValue ?? undefined,
      },
    );
  }

  /** The preview route for `path`, relative to this session's cwd. */
  private fileContentUrl(path: string): string {
    return `/api/files/content?${queryString({ path, session: this.sessionIdValue || undefined })}`;
  }

  /** Copy selection: ⌘C, or Ctrl+Shift+C — never bare Ctrl+C, which is an
   * interrupt the shell must keep receiving. */
  private isCopyChord(event: KeyboardEvent): boolean {
    const key = event.key.toLowerCase();
    return (
      (event.metaKey && !event.ctrlKey && key === "c") ||
      (event.ctrlKey && event.shiftKey && !event.metaKey && key === "c")
    );
  }

  // MARK: Touch selection

  private cancelLongPress(): void {
    if (this.longPressTimer === null) return;
    window.clearTimeout(this.longPressTimer);
    this.longPressTimer = null;
  }

  private stopEdgeScroll(): void {
    this.edgeScroll = null;
    if (this.edgeScrollTimer === null) return;
    window.clearInterval(this.edgeScrollTimer);
    this.edgeScrollTimer = null;
  }

  /** The buffer cell under a viewport point: 0-based column and an absolute
   * row, which is the coordinate space `Terminal.select` speaks. `cellAt`
   * answers in 1-based viewport coordinates, so both axes shift. */
  private bufferCellAt(clientX: number, clientY: number, rect: DOMRect): BufferCell {
    const viewport = this.cellAt(clientX, clientY, rect);
    return {
      col: viewport.col - 1,
      row: this.terminal.buffer.active.viewportY + viewport.row - 1,
    };
  }

  /** Long press: take the run of text under the finger and show the bar.
   * Padding to the full width (no right-trim) means a press past the end of a
   * line lands on whitespace and takes a single cell, rather than jumping
   * backwards to the last word. */
  private beginSelection(clientX: number, clientY: number, rect: DOMRect): void {
    if (this.disposed) return;
    const cell = this.bufferCellAt(clientX, clientY, rect);
    const line = this.terminal.buffer.active.getLine(cell.row)?.translateToString(false) ?? "";
    const span = spanForWord(cell.row, wordRangeAt(line, cell.col));
    this.selectAnchor = cell;
    this.terminal.select(span.column, span.row, span.length);
    this.showSelectionBar();
  }

  private extendSelection(clientX: number, clientY: number, rect: DOMRect): void {
    const anchor = this.selectAnchor;
    if (!anchor) return;
    const focus = this.bufferCellAt(clientX, clientY, rect);
    const span = selectionSpan(anchor, focus, this.terminal.cols);
    if (span.length > 0) this.terminal.select(span.column, span.row, span.length);

    // Dragging into the edge keeps scrolling, so a selection can run past one
    // screen.
    const direction = edgeScrollDirection(clientY - rect.top, rect.height);
    if (direction === 0) {
      this.stopEdgeScroll();
      return;
    }
    // The tick reads this, never its own captured copy. Capturing would strand
    // the scroll on the direction and the finger position it started with: a
    // pane shorter than two edge zones never reports 0 between them, so a drag
    // across the middle flips direction with no stop in between and would keep
    // scrolling the old way — and even without a flip, the selection would
    // extend from where the finger *was* when the scroll began.
    this.edgeScroll = { direction, clientX, clientY, rect };
    if (this.edgeScrollTimer !== null) return;
    this.edgeScrollTimer = window.setInterval(() => {
      const live = this.edgeScroll;
      if (!this.selectAnchor || !live) {
        this.stopEdgeScroll();
        return;
      }
      this.terminal.scrollLines(live.direction);
      const moved = this.bufferCellAt(live.clientX, live.clientY, live.rect);
      const next = selectionSpan(this.selectAnchor, moved, this.terminal.cols);
      if (next.length > 0) this.terminal.select(next.column, next.row, next.length);
    }, EDGE_AUTOSCROLL_MS);
  }

  /** Leave select mode. The selection goes with it: a stale highlight with no
   * way to act on it is worse than none. */
  private endSelection(): void {
    this.pathLinks?.dispose();
    this.pathLinks = null;
    this.preview?.close();
    this.preview = null;
    this.cancelLongPress();
    this.stopEdgeScroll();
    this.selectAnchor = null;
    this.selectionBar?.remove();
    this.selectionBar = null;
    this.terminal.clearSelection();
  }

  private showSelectionBar(): void {
    if (this.selectionBar) return;
    const bar = document.createElement("div");
    bar.className = "selection-bar";
    bar.setAttribute("role", "toolbar");
    bar.setAttribute("aria-label", "Selection actions");

    const button = (label: string, onTap: () => void): HTMLButtonElement => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "selection-action";
      btn.textContent = label;
      // Touch, not click: a click here would first blur the terminal and, on
      // iOS, arrive after the keyboard animation has moved the button.
      btn.addEventListener("touchstart", (event) => {
        event.preventDefault();
        event.stopPropagation();
        onTap();
      });
      btn.addEventListener("click", (event) => {
        event.preventDefault();
        event.stopPropagation();
        onTap();
      });
      return btn;
    };

    bar.append(
      button("Copy", () => this.copySelection()),
      button("Select screen", () => this.selectVisible()),
    );
    // Nothing to paste into a pane that cannot take input.
    if (!this.readOnlyValue && !this.exitedValue) {
      bar.append(button("Paste", () => this.pasteFromClipboard()));
    }
    bar.append(button("Cancel", () => this.endSelection()));

    this.containerEl.append(bar);
    this.selectionBar = bar;
  }

  private copySelection(): void {
    const selection = this.terminal.getSelection();
    if (!selection) {
      this.endSelection();
      return;
    }
    void writeClipboard(selection).then((copied) => {
      this.host.paneFlash(copied ? "Copied" : "Copy failed — clipboard unavailable");
    });
    this.endSelection();
  }

  /** Everything on screen — deliberately not `selectAll()`, which would take
   * the whole 10k-line scrollback. On a phone that is almost never what the
   * tap meant, and there is no practical way to review it before copying. The
   * anchor moves to the top of the view so a following drag still extends from
   * somewhere the user can see. */
  private selectVisible(): void {
    const buffer = this.terminal.buffer.active;
    const top = buffer.viewportY;
    this.selectAnchor = { col: 0, row: top };
    this.terminal.select(0, top, this.terminal.rows * this.terminal.cols);
  }

  /** Paste through xterm so bracketed paste (mode 2004) and newline
   * normalisation apply — sending the bytes ourselves would make a multi-line
   * paste execute line by line. */
  private pasteFromClipboard(): void {
    this.endSelection();
    if (this.readOnlyValue || this.exitedValue) return;
    if (!canReadClipboard()) {
      this.promptThenPaste();
      return;
    }
    void readClipboard().then((text) => {
      if (text) this.terminal.paste(text);
      // A permitted read can still come back empty because the user declined
      // the prompt; the field is the way through that is never denied.
      else this.promptThenPaste();
    });
  }

  private promptThenPaste(): void {
    this.pastePrompt?.close();
    const prompt = promptForPaste(this.containerEl);
    this.pastePrompt = prompt;
    void prompt.result.then((text) => {
      if (this.pastePrompt === prompt) this.pastePrompt = null;
      if (text && !this.disposed && !this.readOnlyValue && !this.exitedValue) {
        this.terminal.paste(text);
        this.focus();
      }
    });
  }

  /** The 1-based terminal cell under a viewport point, for mouse-wheel
   * reporting — a wheel event belongs at the pointer, not the text cursor. */
  private cellAt(clientX: number, clientY: number, rect: DOMRect): { col: number; row: number } {
    const cols = this.terminal.cols;
    const rows = this.terminal.rows;
    const col = rect.width > 0 ? Math.floor(((clientX - rect.left) / rect.width) * cols) + 1 : 1;
    const row = rect.height > 0 ? Math.floor(((clientY - rect.top) / rect.height) * rows) + 1 : 1;
    return {
      col: Math.min(Math.max(col, 1), cols),
      row: Math.min(Math.max(row, 1), rows),
    };
  }

  private wireClipboard(): void {
    const element = this.terminal.element;
    if (!element) return;

    // Clicking anywhere in the pane focuses it.
    element.addEventListener(
      "mousedown",
      () => this.host.paneFocusRequested(this),
      true,
    );

    // Middle-click paste when clipboard read is permitted. Delivered via
    // terminal.paste() so bracketed paste and newline normalization apply,
    // same as a keyboard paste.
    element.addEventListener("mousedown", (event) => {
      if (event.button !== 1 || this.exitedValue || this.readOnlyValue) return;
      event.preventDefault();
      void readClipboard().then((text) => {
        if (text) this.terminal.paste(text);
      });
    });
  }
}
