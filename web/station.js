// The station page's only script; its markup is in station.html.

// ---- Backend API ---------------------------------------------------------------

// Call a backend command. Rejects with the backend's error message.
const invoke = async (command, args = {}) => {
  let response;
  try {
    response = await fetch(`/api/${command}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(args),
    });
  } catch {
    throw "Eclipse WebStation is not running";
  }
  const body = await response.json().catch(() => null);
  if (!response.ok) throw body?.error ?? `HTTP ${response.status}`;
  return body;
};

// ---- Physical controllers ------------------------------------------------------

// Controllers via the Gamepad API. Their input counts only while this window has focus.

const POLL_MS = 16;
/** While any input is active, resend unchanged state this often; the backend zeroes pads after 500 ms of silence. */
const HEARTBEAT_MS = 150;

// Buttons in the W3C "standard" gamepad layout.
const STANDARD_BUTTONS = [
  "a", "b", "x", "y",
  "left_bumper", "right_bumper",
  null, null, // triggers: analog, handled separately
  "back", "start",
  "left_stick_button", "right_stick_button",
  "dpad_up", "dpad_down", "dpad_left", "dpad_right",
  "guide",
];

const round = (value) => Math.round((value || 0) * 1000) / 1000 || 0;

/** FTC gamepad state from a Gamepad in the standard layout (up is negative). */
const toState = (gamepad, active) => {
  const state = {
    left_stick_x: 0, left_stick_y: 0, right_stick_x: 0, right_stick_y: 0,
    left_trigger: 0, right_trigger: 0,
  };
  for (const name of STANDARD_BUTTONS) if (name) state[name] = false;
  if (!active) return state;
  const axis = (i) => round(gamepad.axes[i]);
  const button = (i) => gamepad.buttons[i] ?? { pressed: false, value: 0 };
  state.left_stick_x = axis(0);
  state.left_stick_y = axis(1);
  state.right_stick_x = axis(2);
  state.right_stick_y = axis(3);
  state.left_trigger = round(button(6).value);
  state.right_trigger = round(button(7).value);
  STANDARD_BUTTONS.forEach((name, i) => {
    if (name) state[name] = button(i).pressed;
  });
  return state;
};

const createBrowserGamepads = () => {
  const supported = window.isSecureContext && typeof navigator.getGamepads === "function";
  const view = { count: 0, active: true, nonStandard: false };

  /** The connected controllers as `update_gamepads` entries. */
  const read = () => {
    if (!supported) return [];
    const active = document.visibilityState === "visible" && document.hasFocus();
    const gamepads = [...navigator.getGamepads()].filter((g) => g && g.connected);
    view.active = active;
    view.count = gamepads.length;
    view.nonStandard = gamepads.some((g) => g.mapping !== "standard");
    return gamepads.map((g) => ({ index: g.index, id: g.id, state: toState(g, active) }));
  };

  /** A hint for the gamepad card, or "" when everything is fine. */
  const notice = () => {
    if (!supported) {
      return "This browser can't read controllers at this address. Open the UI at http://127.0.0.1 or http://localhost to use one; the virtual gamepad works either way.";
    }
    if (view.count && !view.active) return "Controllers paused: this window is not focused.";
    if (view.nonStandard) {
      return "A controller has no standard mapping in this browser, so its buttons may be mislabeled. Try another browser, or switch the controller to XInput mode.";
    }
    return "";
  };

  return { read, notice };
};

// ---- Gamepad panel -------------------------------------------------------------

// The panel draws the pad that drives gamepad1: a physical controller (read-only) or the virtual one.

// [KeyboardEvent.code, control, label]. Codes are key positions, so non-QWERTY layouts work too.
const KEY_BINDINGS = [
  ["KeyW", "ls_up", "W"], ["KeyA", "ls_left", "A"], ["KeyS", "ls_down", "S"], ["KeyD", "ls_right", "D"],
  ["ArrowUp", "rs_up", "↑"], ["ArrowLeft", "rs_left", "←"], ["ArrowDown", "rs_down", "↓"], ["ArrowRight", "rs_right", "→"],
  ["KeyT", "dpad_up", "T"], ["KeyG", "dpad_down", "G"], ["KeyF", "dpad_left", "F"], ["KeyH", "dpad_right", "H"],
  ["KeyI", "y", "I"], ["KeyJ", "x", "J"], ["KeyL", "b", "L"], ["KeyK", "a", "K"],
  ["KeyQ", "left_bumper", "Q"], ["KeyE", "left_trigger", "E"],
  ["KeyU", "right_bumper", "U"], ["KeyO", "right_trigger", "O"],
  ["ShiftLeft", "precision", "Shift"], ["ShiftRight", "precision", "Shift"],
];
const CONTROL_BY_CODE = new Map(KEY_BINDINGS.map(([code, control]) => [code, control]));

const BUTTONS = [
  "a", "b", "x", "y", "back", "start", "guide", "left_bumper", "right_bumper",
  "left_stick_button", "right_stick_button", "dpad_up", "dpad_down", "dpad_left", "dpad_right",
];

/** Fraction of full travel while Shift is held, for fine positioning. */
const PRECISION_SCALE = 0.5;
/** How far a stick cap moves on screen at full deflection (SVG units). */
const STICK_TRAVEL = 13;
const STICK_GRAB_RADIUS = 36;
/** Width of a trigger, which fills from the left as it is pulled. */
const TRIGGER_WIDTH = 78;

const STICKS = {
  left: { cx: 232.5, cy: 187.5 },
  right: { cx: 472.5, cy: 277.5 },
};

/** Xbox-style layout (left stick above the D-pad) with PlayStation face symbols, as the SDK maps them. */
const svgMarkup = () => {
  // A key cap with its key, centered on (x, y). Hidden while a controller drives gamepad1.
  const key = (x, y, label) => `
    <g class="vp-hint vp-key">
      <rect x="${x - 9.5}" y="${y - 9.5}" width="19" height="19" rx="4" />
      <text x="${x}" y="${y + 4}">${label}</text>
    </g>`;
  const trigger = (side, x) => `
    <g class="vp-ctl" data-control="${side}_trigger">
      <rect x="${x}" y="42" width="${TRIGGER_WIDTH}" height="33" rx="15" class="vp-shell" />
      <rect x="${x}" y="42" width="0" height="33" rx="15" class="vp-trigger-fill" data-fill="${side}_trigger" />
      <text x="${x + TRIGGER_WIDTH / 2}" y="63" class="vp-label">${side === "left" ? "LT" : "RT"}</text>
    </g>`;
  const bumper = (side, d, labelX) => `
    <g class="vp-ctl" data-control="${side}_bumper">
      <path d="${d}" class="vp-shell vp-press" />
      <text x="${labelX}" y="100" class="vp-label">${side === "left" ? "LB" : "RB"}</text>
    </g>`;
  const stick = (side, [up, left, down, right]) => {
    const { cx, cy } = STICKS[side];
    return `
      <g class="vp-ctl vp-stick" data-control="${side}_stick_button" data-stick="${side}">
        <circle cx="${cx}" cy="${cy}" r="51" class="vp-ring" />
        <g data-cap="${side}">
          <circle cx="${cx}" cy="${cy}" r="36" class="vp-cap vp-press" />
        </g>
      </g>
      ${key(cx, cy - 64, up)}
      ${key(cx - 64, cy, left)}
      ${key(cx, cy + 64, down)}
      ${key(cx + 64, cy, right)}`;
  };
  // Drawn as shapes, not glyphs, so they look the same in every font. A physical
  // controller needs no key hints, so it shows the letters A/B/X/Y instead: with
  // the keyboard the letters would be mistaken for the keys to press.
  const SYMBOLS = {
    cross: (x, y) => `<path d="M ${x - 6.5} ${y - 6.5} L ${x + 6.5} ${y + 6.5} M ${x + 6.5} ${y - 6.5} L ${x - 6.5} ${y + 6.5}" />`,
    circle: (x, y) => `<circle cx="${x}" cy="${y}" r="7" />`,
    square: (x, y) => `<rect x="${x - 6.5}" y="${y - 6.5}" width="13" height="13" />`,
    triangle: (x, y) => `<path d="M ${x} ${y - 8} L ${x + 7.5} ${y + 5} L ${x - 7.5} ${y + 5} Z" />`,
  };
  const face = (control, cx, cy, symbol, keyLabel, keyX, keyY) => `
    <g class="vp-ctl vp-face" data-control="${control}">
      <circle cx="${cx}" cy="${cy}" r="18" class="vp-button vp-press" />
      <g class="vp-face-symbol">${SYMBOLS[symbol](cx, cy)}</g>
      <text x="${cx}" y="${cy + 6}" class="vp-face-letter">${control.toUpperCase()}</text>
    </g>
    ${key(keyX, keyY, keyLabel)}`;
  // D-pad centered on (307.5, 277.5): four arms around a fixed hub.
  const dpadArm = (control, x, y, w, h) =>
    `<rect class="vp-ctl vp-dpad-arm vp-press" data-control="${control}" x="${x}" y="${y}" width="${w}" height="${h}" rx="4" />`;

  return `
  <svg class="vpad-svg" viewBox="0 30 780 450" role="img" aria-label="Gamepad">
    ${trigger("left", 195)}
    ${trigger("right", 507)}
    ${key(178, 58, "E")}
    ${key(602, 58, "O")}

    <path class="vp-body" d="M 210 105 C 285 90, 495 90, 570 105 C 645 117, 682.5 150, 702 217.5
      C 727.5 307.5, 757.5 390, 732 435 C 712.5 468, 660 465, 637.5 435 C 607.5 390, 585 360, 540 357
      L 240 357 C 195 360, 172.5 390, 142.5 435 C 120 465, 67.5 468, 48 435
      C 22.5 390, 52.5 307.5, 78 217.5 C 97.5 150, 135 117, 210 105 Z" />

    ${bumper("left", "M 159 123 C 168 87, 231 72, 294 87 L 291 105 C 234 93, 189 102, 177 129 Z", 228)}
    ${bumper("right", "M 621 123 C 612 87, 549 72, 486 87 L 489 105 C 546 93, 591 102, 603 129 Z", 552)}
    ${key(143, 110, "Q")}
    ${key(637, 110, "U")}

    ${stick("left", ["W", "A", "S", "D"])}

    <circle cx="307.5" cy="277.5" r="48" class="vp-ring" />
    ${dpadArm("dpad_up", 293.5, 239.5, 28, 26)}
    ${dpadArm("dpad_down", 293.5, 289.5, 28, 26)}
    ${dpadArm("dpad_left", 269.5, 263.5, 26, 28)}
    ${dpadArm("dpad_right", 319.5, 263.5, 26, 28)}
    <rect x="293.5" y="263.5" width="28" height="28" class="vp-dpad-hub" />
    ${key(307.5, 251, "T")}
    ${key(307.5, 304, "G")}
    ${key(281, 277.5, "F")}
    ${key(334, 277.5, "H")}

    ${face("y", 547.5, 150, "triangle", "I", 547.5, 120)}
    ${face("x", 510, 187.5, "square", "J", 480, 187.5)}
    ${face("b", 585, 187.5, "circle", "L", 615, 187.5)}
    ${face("a", 547.5, 225, "cross", "K", 547.5, 255)}

    ${stick("right", ["↑", "←", "↓", "→"])}
  </svg>`;
};

const createGamepadPanel = ({ mount, title, onChange }) => {
  mount.innerHTML = `
    <p class="vpad-status" aria-live="polite"></p>
    <div class="gamepad-view">
      ${svgMarkup()}
      <p class="gamepad-hint">Hold Shift for half speed</p>
    </div>
    <p class="gamepad-others muted"></p>`;

  const statusEl = mount.querySelector(".vpad-status");
  const othersEl = mount.querySelector(".gamepad-others");
  const svg = mount.querySelector("svg");
  const controlEls = [...mount.querySelectorAll("[data-control]")];
  const fills = [...mount.querySelectorAll("[data-fill]")];
  const caps = Object.fromEntries([...mount.querySelectorAll("[data-cap]")].map((el) => [el.dataset.cap, el]));

  const view = {
    /** "virtual" or "physical": which gamepad drives gamepad1. */
    mode: "virtual",
    physicalName: "",
    /** Physical keys held, as KeyboardEvent.code. */
    keys: new Set(),
    /** Controls held with the mouse, keyed by pointerId. */
    pointerControls: new Map(),
    /** Sticks being dragged with the mouse: side -> {pointerId, x, y}. */
    drags: new Map(),
    paused: "",
  };

  const isVirtual = () => view.mode === "virtual";

  const held = (control) => {
    for (const code of view.keys) if (CONTROL_BY_CODE.get(code) === control) return true;
    for (const value of view.pointerControls.values()) if (value === control) return true;
    return false;
  };

  const stickFromKeys = (prefix, scale) => {
    let x = (held(`${prefix}_right`) ? 1 : 0) - (held(`${prefix}_left`) ? 1 : 0);
    // FTC convention: pushing the stick up is negative.
    let y = (held(`${prefix}_down`) ? 1 : 0) - (held(`${prefix}_up`) ? 1 : 0);
    // Diagonals stay on the unit circle, like a real stick.
    const length = Math.hypot(x, y);
    if (length > 1) {
      x /= length;
      y /= length;
    }
    return [x * scale, y * scale];
  };

  const computeState = () => {
    const scale = held("precision") ? PRECISION_SCALE : 1;
    let [lx, ly] = stickFromKeys("ls", scale);
    let [rx, ry] = stickFromKeys("rs", scale);
    const left = view.drags.get("left");
    if (left) [lx, ly] = [left.x, left.y];
    const right = view.drags.get("right");
    if (right) [rx, ry] = [right.x, right.y];
    const round = (value) => Math.round(value * 1000) / 1000 || 0;
    const pad = {
      left_stick_x: round(lx),
      left_stick_y: round(ly),
      right_stick_x: round(rx),
      right_stick_y: round(ry),
      left_trigger: held("left_trigger") ? scale : 0,
      right_trigger: held("right_trigger") ? scale : 0,
    };
    for (const button of BUTTONS) pad[button] = held(button);
    return pad;
  };

  const render = (pad) => {
    for (const el of controlEls) {
      const value = pad[el.dataset.control];
      el.classList.toggle("on", value === true || value > 0);
    }
    for (const el of fills) {
      el.setAttribute("width", String(TRIGGER_WIDTH * (pad[el.dataset.fill] || 0)));
    }
    const move = (side, x, y) =>
      caps[side].setAttribute("transform", `translate(${(x || 0) * STICK_TRAVEL} ${(y || 0) * STICK_TRAVEL})`);
    move("left", pad.left_stick_x, pad.left_stick_y);
    move("right", pad.right_stick_x, pad.right_stick_y);
  };

  /** The virtual pad's state; at rest while a controller drives gamepad1. */
  const state = () => computeState();

  const send = () => {
    if (isVirtual()) render(computeState());
    onChange();
  };

  const releaseAll = (reason) => {
    view.keys.clear();
    view.pointerControls.clear();
    view.drags.clear();
    if (reason !== undefined) view.paused = reason;
    renderStatusLine();
    send();
  };

  const isTextField = (target) => {
    if (target instanceof HTMLTextAreaElement || target instanceof HTMLSelectElement) return true;
    if (!(target instanceof HTMLInputElement)) return false;
    return !["checkbox", "radio", "button", "submit", "file", "range"].includes(target.type);
  };

  const onKeyDown = (event) => {
    if (!isVirtual()) return;
    // macOS drops keyup for keys released while Cmd is held; start clean.
    if (event.key === "Meta") {
      releaseAll();
      return;
    }
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    if (isTextField(event.target)) return;
    if (!CONTROL_BY_CODE.has(event.code)) return;
    // Keep mapped keys from typing, triggering shortcuts, scrolling or moving the selection.
    event.preventDefault();
    event.stopPropagation();
    if (view.paused) {
      view.paused = "";
      renderStatusLine();
    }
    view.keys.add(event.code);
    send();
  };

  const onKeyUp = (event) => {
    if (!view.keys.has(event.code)) return;
    event.preventDefault();
    event.stopPropagation();
    view.keys.delete(event.code);
    send();
  };

  const svgPoint = (event) => {
    const matrix = svg.getScreenCTM();
    if (!matrix) return null;
    return new DOMPoint(event.clientX, event.clientY).matrixTransform(matrix.inverse());
  };

  const updateDrag = (side, event) => {
    const point = svgPoint(event);
    if (!point) return;
    const { cx, cy } = STICKS[side];
    let x = (point.x - cx) / STICK_GRAB_RADIUS;
    let y = (point.y - cy) / STICK_GRAB_RADIUS;
    const length = Math.hypot(x, y);
    if (length > 1) {
      x /= length;
      y /= length;
    }
    view.drags.set(side, { pointerId: event.pointerId, x, y });
  };

  svg.addEventListener("pointerdown", (event) => {
    if (!isVirtual()) return;
    const target = event.target.closest("[data-control]");
    if (!target || event.button !== 0) return;
    event.preventDefault();
    svg.setPointerCapture(event.pointerId);
    const stickSide = target.dataset.stick;
    if (stickSide) {
      // Dragging a stick moves it; a click without moving does nothing.
      updateDrag(stickSide, event);
    } else {
      view.pointerControls.set(event.pointerId, target.dataset.control);
    }
    send();
  });

  svg.addEventListener("pointermove", (event) => {
    for (const [side, drag] of view.drags) {
      if (drag.pointerId === event.pointerId) {
        updateDrag(side, event);
        send();
      }
    }
  });

  const endPointer = (event) => {
    view.pointerControls.delete(event.pointerId);
    for (const [side, drag] of view.drags) {
      if (drag.pointerId === event.pointerId) view.drags.delete(side);
    }
    send();
  };
  svg.addEventListener("pointerup", endPointer);
  svg.addEventListener("pointercancel", endPointer);
  svg.addEventListener("lostpointercapture", endPointer);

  // Capture phase, so mapped keys reach the gamepad before page controls.
  window.addEventListener("keydown", onKeyDown, true);
  window.addEventListener("keyup", onKeyUp, true);
  window.addEventListener("blur", () => {
    if (isVirtual()) releaseAll("Paused: click this page to keep driving");
  });
  window.addEventListener("focus", () => {
    if (view.paused) {
      view.paused = "";
      renderStatusLine();
    }
  });
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) releaseAll("Paused: page hidden");
  });
  document.addEventListener("focusin", (event) => {
    if (isVirtual() && isTextField(event.target)) releaseAll();
    renderStatusLine();
  });
  document.addEventListener("focusout", () => window.setTimeout(renderStatusLine));

  const renderStatusLine = () => {
    let text;
    let kind = "ok";
    if (!isVirtual()) {
      // The title already names the controller, and it is always gamepad1.
      text = "";
    } else if (view.paused) {
      text = view.paused;
      kind = "warn";
    } else if (isTextField(document.activeElement)) {
      text = "Typing in a field: keys not captured";
      kind = "warn";
    } else {
      // Normal keyboard/mouse use needs no status line.
      text = "";
    }
    if (statusEl.textContent !== text) statusEl.textContent = text;
    statusEl.dataset.kind = kind;
  };

  /** Feed the polled gamepad status in: show whichever gamepad drives gamepad1. */
  const syncStatus = (status) => {
    const pads = status.pads ?? [];
    const driver = pads.find((pad) => pad.user === 1);
    const mode = driver && !driver.is_virtual ? "physical" : "virtual";
    if (mode !== view.mode) {
      view.mode = mode;
      // Hand-over: drop anything held on the virtual gamepad.
      if (mode === "physical") releaseAll("");
      mount.classList.toggle("is-physical", mode === "physical");
    }
    view.physicalName = mode === "physical" ? driver.name : "";
    const heading = view.physicalName || "Virtual Gamepad";
    if (title.textContent !== heading) title.textContent = heading;
    if (mode === "physical") render(driver.state);
    const others = pads.filter((pad) => !pad.is_virtual && pad !== driver).map((pad) => pad.name);
    const othersText = others.length ? `Also connected, not used: ${others.join(", ")}` : "";
    if (othersEl.textContent !== othersText) othersEl.textContent = othersText;
    renderStatusLine();
  };

  title.textContent = "Virtual Gamepad";
  render(computeState());
  renderStatusLine();

  return { state, syncStatus };
};

// ---- Station -------------------------------------------------------------------

const state = {
  /** From #connectionStatus: the robot does not answer, or another device holds it. */
  stale: false,
  /** From #connectionStatus: a config change is restarting the robot. */
  configApplying: false,
  timerStart: null,
  timerInterval: null,
  dialogConfig: "",
  dialogBusy: false,
  programFlavor: "TELEOP",
  programChoice: "",
  program: "",
  /** Focus Init once the column shows the newly chosen program. */
  focusInit: false,
};

const elements = {
  poller: document.querySelector("#poller"),
  header: document.querySelector(".app-header"),
  programChoice: document.querySelector("#programChoice"),
  programDialog: document.querySelector("#programDialog"),
  programDialogHeading: document.querySelector("#programDialogHeading"),
  programDialogChooseBtn: document.querySelector("#programDialogChooseBtn"),
  programDialogCancel: document.querySelector("#programDialogCancel"),
  timer: document.querySelector("#timer"),
  timerBox: document.querySelector("#timerBox"),
  configDialog: document.querySelector("#configDialog"),
  configDialogCancel: document.querySelector("#configDialogCancel"),
  configDialogMessage: document.querySelector("#configDialogMessage"),
  configDialogNewBtn: document.querySelector("#configDialogNewBtn"),
  configDialogActivateBtn: document.querySelector("#configDialogActivateBtn"),
  configDialogFile: document.querySelector("#configDialogFile"),
  progressDialog: document.querySelector("#progressDialog"),
  progressTitle: document.querySelector("#progressTitle"),
  progressBar: document.querySelector("#progressBar"),
  progressMessage: document.querySelector("#progressMessage"),
  progressOk: document.querySelector("#progressOk"),
  shell: document.querySelector(".shell"),
  gamepadPanel: document.querySelector("#gamepadPanel"),
  gamepadHeading: document.querySelector("#gamepadHeading"),
  gamepadNotice: document.querySelector("#gamepadNotice"),
};

const gamepadPanel = createGamepadPanel({
  mount: elements.gamepadPanel,
  title: elements.gamepadHeading,
  onChange: () => sendGamepads(),
});
const browserPads = createBrowserGamepads();

const atRest = (state) => Object.values(state).every((value) => !value);

// One report holds every pad. Unchanged state is resent only while input is active; at rest, silence is safe.
const gamepadReport = { lastSent: "", lastSentAt: 0, inFlight: false };
const sendGamepads = () => {
  const pads = [{ virtual: true, state: gamepadPanel.state() }, ...browserPads.read()];
  const notice = browserPads.notice();
  if (elements.gamepadNotice.textContent !== notice) elements.gamepadNotice.textContent = notice;
  const serialized = JSON.stringify(pads);
  if (serialized === gamepadReport.lastSent) {
    const idle = pads.every((pad) => atRest(pad.state));
    if (idle || performance.now() - gamepadReport.lastSentAt < HEARTBEAT_MS) return;
  }
  if (gamepadReport.inFlight) return; // the next tick sends the latest state
  gamepadReport.inFlight = true;
  gamepadReport.lastSent = serialized;
  gamepadReport.lastSentAt = performance.now();
  invoke("update_gamepads", { pads })
    .then(renderGamepads)
    .catch(() => {
      gamepadReport.lastSent = "";
    })
    .finally(() => {
      gamepadReport.inFlight = false;
    });
};
window.setInterval(sendGamepads, POLL_MS);
window.addEventListener("gamepadconnected", sendGamepads);
window.addEventListener("gamepaddisconnected", sendGamepads);


// ---- Robot message: polls replace it, so the document listens (in capture: `cancel` does not bubble).

document.addEventListener("click", (event) => {
  if (event.target.closest("#robotMessageDismiss")) dismissRobotMessage();
});

// Esc dismisses, except for messages the user cannot clear (peer conflict).
document.addEventListener("cancel", (event) => {
  if (event.target.id !== "robotMessage") return;
  event.preventDefault();
  if (event.target.dataset.dismissible === "true") dismissRobotMessage();
}, true);

const dismissRobotMessage = async () => {
  const dialog = $("#robotMessage");
  // Don't reopen it before the clear lands. A new message comes as a new element.
  dialog.dataset.dismissed = "true";
  dialog.close();
  try {
    await invoke("clear_robot_message");
  } catch {
    // ignore: nothing to clear if disconnected
  }
};

// A modal can only be opened from JS: open it when the server sent a message.
const syncRobotMessage = () => {
  const dialog = $("#robotMessage");
  const show = dialog.hasAttribute("data-show") && !dialog.dataset.dismissed;
  if (show && !dialog.open) {
    dialog.showModal();
    dialog.querySelector("#robotMessageDismiss")?.focus();
  } else if (!show && dialog.open) {
    dialog.close();
  }
};

// ---- Header: its columns are rendered by the server and replaced by polls.

const setProgram = (name) => {
  state.program = name;
  elements.programChoice.value = name;
};

const downloadActiveConfig = async (link) => {
  const name = link.dataset.config;
  if (!name || !link.hasAttribute("href")) return;
  await runAction(async () => {
    const { xml } = await invoke("download_config_xml", { configName: name });
    const url = URL.createObjectURL(new Blob([xml], { type: "application/xml" }));
    const anchor = document.createElement("a");
    anchor.href = url;
    anchor.download = name.toLowerCase().endsWith(".xml") ? name : `${name}.xml`;
    anchor.click();
    URL.revokeObjectURL(url);
  }, (message) => showNotice("Download failed", message));
};

const openConfigDialog = async () => {
  await refreshList("#configDialogList");
  if (elements.configDialog.open) return;
  state.dialogConfig = activeConfig();
  elements.configDialogMessage.textContent = "";
  renderConfigDialog(true);
  elements.configDialog.showModal();
  $("#configDialogList").focus();
};

const headerActions = {
  // Same steps as the Driver Station: choose, Init, Start, Stop.
  initProgramBtn: async (button) => {
    if (!state.program) return;
    button.disabled = true;
    await runAction(() => invoke("init_op_mode", { name: state.program }));
    stopTimer();
  },
  startProgramBtn: async () => {
    const name = activeProgram();
    if (!name) return;
    await runAction(() => invoke("run_op_mode", { name }));
    startTimer();
  },
  stopProgramBtn: async () => {
    await runAction(() => invoke("stop_op_mode"));
    stopTimer();
  },
  activeConfig: downloadActiveConfig,
  headerChangeBtn: openConfigDialog,
  runTeleOpBtn: () => openProgramDialog("TELEOP"),
  runAutoBtn: () => openProgramDialog("AUTONOMOUS"),
  disconnectBtn: async () => {
    await runAction(async () => {
      await invoke("disconnect_robot");
      window.location.assign("/");
    });
  },
};

// The columns are replaced by polls, so the header listens for their clicks.
elements.header.addEventListener("click", async (event) => {
  const target = event.target.closest("#headerInfo button, #headerInfo a");
  const action = headerActions[target?.id];
  if (!action || target.disabled) return;
  event.preventDefault();
  await action(target);
  // Show the result now, even if the robot state did not change (e.g. an error).
  poll({ forceSwap: "#headerInfo" });
});

elements.configDialogCancel.addEventListener("click", () => elements.configDialog.close());

// ---- Dialog lists: rows are part of the page; the selection stays here.

const listNames = (list, filter = "") => [...list.querySelectorAll(`[data-value]${filter}`)].map((row) => row.dataset.value);

const markSelected = (list, value, scroll) => {
  for (const row of list.querySelectorAll("[data-value]")) {
    const selected = row.dataset.value === value;
    row.classList.toggle("selected", selected);
    row.setAttribute("aria-selected", selected ? "true" : "false");
    if (selected && scroll) row.scrollIntoView({ block: "nearest" });
  }
};

// Click and arrows move the selection; each dialog handles Enter. Polls replace the list, so the dialog listens.
const bindListbox = (dialog, { names: listed, choice, choose, render }) => {
  dialog.addEventListener("click", (event) => {
    const row = event.target.closest(".opmode-list [data-value]");
    if (!row) return;
    choose(row.dataset.value);
    render();
  });
  dialog.addEventListener("keydown", (event) => {
    if (!event.target.closest(".opmode-list")) return;
    const names = listed();
    if (!names.length) return;
    const index = Math.max(0, names.indexOf(choice()));
    let next = index;
    if (event.key === "ArrowDown") next = Math.min(names.length - 1, index + 1);
    if (event.key === "ArrowUp") next = Math.max(0, index - 1);
    if (event.key === "Home") next = 0;
    if (event.key === "End") next = names.length - 1;
    if (next !== index || !choice()) {
      event.preventDefault();
      choose(names[next]);
      render(true);
    }
  });
};

// ---- Program dialog: choose a TeleOp or Auto OpMode for Init and Start.

const PROGRAM_TITLES = { TELEOP: "TeleOp", AUTONOMOUS: "Autonomous" };

elements.programDialogCancel.addEventListener("click", () => elements.programDialog.close());

const openProgramDialog = async (flavor) => {
  await refreshList("#programDialogList");
  if (elements.programDialog.open) return;
  state.programFlavor = flavor;
  // CSS shows only this flavor's rows.
  elements.programDialog.dataset.flavor = flavor;
  const names = programNames();
  state.programChoice = names.includes(state.program) ? state.program : names[0] ?? "";
  elements.programDialogHeading.textContent = PROGRAM_TITLES[flavor];
  renderProgramDialog(true);
  elements.programDialog.showModal();
  $("#programDialogList").focus();
};

const programNames = () => listNames($("#programDialogList"), `[data-flavor="${state.programFlavor}"]`);

const renderProgramDialog = (scrollSelected = false) => {
  markSelected($("#programDialogList"), state.programChoice, scrollSelected);
  elements.programDialogChooseBtn.disabled = state.stale
    || state.configApplying
    || !programNames().includes(state.programChoice);
};

elements.programDialog.addEventListener("keydown", (event) => {
  if (event.ctrlKey || event.metaKey || event.altKey || event.target.closest("button")) return;
  if (event.key === "Enter") {
    event.preventDefault();
    elements.programDialogChooseBtn.click();
  }
});

bindListbox(elements.programDialog, {
  names: programNames,
  choice: () => state.programChoice,
  choose: (name) => { state.programChoice = name; },
  render: renderProgramDialog,
});

elements.programDialog.addEventListener("dblclick", (event) => {
  if (event.target.closest("#programDialogList [data-value]")) elements.programDialogChooseBtn.click();
});

elements.programDialogChooseBtn.addEventListener("click", () => {
  if (!state.programChoice || elements.programDialogChooseBtn.disabled) return;
  setProgram(state.programChoice);
  elements.programDialog.close();
  state.focusInit = true;
  poll();
});

// The OpMode the robot reports as initialized or running, if any.
const activeProgram = () => {
  const program = $("#activeProgram");
  return program?.hasAttribute("data-active") ? program.dataset.program : "";
};

const activeConfig = () => $("#activeConfig")?.dataset.config ?? "";

const renderConfigDialog = (scrollSelected = false) => {
  const list = $("#configDialogList");
  const activeName = activeConfig();
  markSelected(list, state.dialogConfig, scrollSelected);
  const busy = state.dialogBusy || state.configApplying || state.stale;
  // Activating the config that is already active would only restart the robot.
  elements.configDialogActivateBtn.disabled = busy
    || state.dialogConfig === activeName
    || !listNames(list).includes(state.dialogConfig);
  elements.configDialogNewBtn.disabled = busy;
};

// Esc is handled by <dialog> itself. A focused button keeps its own Enter.
elements.configDialog.addEventListener("keydown", (event) => {
  if (event.ctrlKey || event.metaKey || event.altKey || event.target.closest("button")) return;
  if (event.key === "Enter") {
    event.preventDefault();
    elements.configDialogActivateBtn.click();
  } else if (event.key === "n" || event.key === "N") {
    event.preventDefault();
    elements.configDialogNewBtn.click();
  }
});

bindListbox(elements.configDialog, {
  names: () => listNames($("#configDialogList")),
  choice: () => state.dialogConfig,
  choose: (name) => { state.dialogConfig = name; },
  render: renderConfigDialog,
});

elements.configDialogActivateBtn.addEventListener("click", async () => {
  const name = state.dialogConfig;
  if (!name || state.dialogBusy) return;
  elements.configDialog.close();
  showProgress(`Activating ${name}`, "Restarting the robot...");
  try {
    const result = await invoke("activate_config", { configName: name });
    await invoke("refresh_robot");
    const active = result.active_config?.name;
    if (!active || active.toLowerCase() !== name.toLowerCase()) {
      showNotice("Activate failed", `Activation sent for ${name}, but the active config is ${active ?? "unknown"}.`);
    }
  } catch (error) {
    showNotice("Activate failed", `Could not activate ${name}: ${error}`);
  }
});

// The real duration is unknown, so the bar runs for a fixed time for now.
const PROGRESS_MS = 7000;
let progressTimer = null;

const showProgress = (title, message) => {
  window.clearInterval(progressTimer);
  elements.progressTitle.textContent = title;
  elements.progressMessage.textContent = message;
  elements.progressOk.classList.add("hidden");
  elements.progressBar.classList.remove("hidden");
  elements.progressBar.value = 0;
  elements.progressDialog.showModal();
  const start = Date.now();
  progressTimer = window.setInterval(() => {
    const elapsed = Date.now() - start;
    elements.progressBar.value = Math.min(100, (elapsed / PROGRESS_MS) * 100);
    if (elapsed >= PROGRESS_MS) {
      window.clearInterval(progressTimer);
      elements.progressDialog.close();
    }
  }, 50);
};

// Results and errors stay on screen until OK, even after the bar has finished.
const showNotice = (title, message) => {
  window.clearInterval(progressTimer);
  elements.progressTitle.textContent = title;
  elements.progressMessage.textContent = message;
  elements.progressBar.classList.add("hidden");
  elements.progressOk.classList.remove("hidden");
  if (!elements.progressDialog.open) elements.progressDialog.showModal();
  elements.progressOk.focus();
};

elements.progressOk.addEventListener("click", () => elements.progressDialog.close());

// Esc must not hide the bar while the robot restarts.
elements.progressDialog.addEventListener("cancel", (event) => {
  if (elements.progressOk.classList.contains("hidden")) event.preventDefault();
});

elements.configDialogNewBtn.addEventListener("click", () => {
  elements.configDialogFile.value = "";
  elements.configDialogFile.click();
});

elements.configDialogFile.addEventListener("change", async () => {
  const file = elements.configDialogFile.files?.[0];
  if (!file) return;
  const name = file.name.replace(/\.xml$/i, "");
  await runDialogAction(`Uploading ${name}...`, async () => {
    const xml = await file.text();
    const result = await invoke("upload_config_xml", { configName: name, xml });
    await invoke("refresh_robot");
    state.dialogConfig = name;
    const warnings = result.validation.warnings.length
      ? ` (${result.validation.warnings.join("; ")})`
      : "";
    // The RC activates every config it saves; say so instead of hiding it.
    setDialogMessage(`Uploaded ${name}; the robot made it the active config.${warnings}`);
  }, "Upload failed");
});

const runDialogAction = async (progress, action, failure) => {
  state.dialogBusy = true;
  setDialogMessage(progress);
  renderConfigDialog();
  try {
    await action();
  } catch (error) {
    setDialogMessage(`${failure}: ${error}`);
  } finally {
    state.dialogBusy = false;
    // An upload adds a config, so the open dialog needs the new list.
    await refreshList("#configDialogList");
    renderConfigDialog(true);
  }
};

const setDialogMessage = (message) => {
  elements.configDialogMessage.textContent = message;
};

const renderGamepads = (status) => gamepadPanel.syncStatus(status);

// ---- Polling: #poller fetches /station every 500 ms, and htmx swaps its hx-select-oob sections by id.

const $ = (selector) => document.querySelector(selector);

// The poll sends each section's version and gets only changed ones, so a swap never loses a click.
const SECTIONS = elements.poller.getAttribute("hx-select-oob").split(",").map((id) => id.trim().slice(1));
// The dialog lists are not polled: they are fetched just before a dialog opens.
const ON_DEMAND = new Set(["configDialogList", "programDialogList"]);
// Resolved when the poll that asked for a list is done; `waiting` are not sent yet.
const listWaiters = { waiting: [], sent: [] };

elements.poller.addEventListener("htmx:configRequest", (event) => {
  for (const id of SECTIONS) {
    const section = document.getElementById(id);
    const forced = section.dataset.forceSwap;
    const wanted = section.dataset.wanted;
    delete section.dataset.forceSwap;
    delete section.dataset.wanted;
    if (ON_DEMAND.has(id) && !wanted && !forced) continue;
    event.detail.parameters[id] = forced ? "" : section.dataset.version;
  }
  listWaiters.sent.push(...listWaiters.waiting);
  listWaiters.waiting = [];
});

elements.poller.addEventListener("htmx:afterRequest", () => {
  for (const resolve of listWaiters.sent.splice(0)) resolve();
  renderPage();
  if (state.focusInit) {
    state.focusInit = false;
    $("#initProgramBtn")?.focus();
  }
});

// Poll now. `forceSwap` names a section to swap even if unchanged, e.g. to undo a disabled button.
const poll = ({ forceSwap } = {}) => {
  if (forceSwap) $(forceSwap).dataset.forceSwap = "true";
  htmx.trigger(elements.poller, "refresh");
};

// Fetch a dialog list now (only if it changed); resolves once it is swapped in.
const refreshList = (selector) => new Promise((resolve) => {
  $(selector).dataset.wanted = "true";
  listWaiters.waiting.push(resolve);
  htmx.trigger(elements.poller, "refresh");
});

// Polls swap the header section, so "working" is a class on the header itself.
const runAction = async (action, onError = (message) => showNotice("Action failed", message)) => {
  elements.header.classList.add("working");
  try {
    await action();
  } catch (error) {
    onError(String(error));
  } finally {
    elements.header.classList.remove("working");
  }
};

// Page state the server rendered: read it from the sections after each poll.
const renderPage = () => {
  const title = $("#headerInfo").dataset.title;
  if (title && document.title !== title) document.title = title;
  const status = $("#connectionStatus");
  state.stale = status.hasAttribute("data-stale");
  state.configApplying = status.hasAttribute("data-applying");
  elements.shell.classList.toggle("stale", state.stale);
  // The robot's own state wins. After Stop it stays the chosen program, as on the Driver Station.
  const program = activeProgram();
  if (program && program !== state.program) setProgram(program);

  syncRobotMessage();
  if (elements.configDialog.open) renderConfigDialog();
  if (elements.programDialog.open) renderProgramDialog();
};

const startTimer = () => {
  state.timerStart = Date.now();
  window.clearInterval(state.timerInterval);
  state.timerInterval = window.setInterval(renderTimer, 250);
  renderTimer();
};

const stopTimer = () => {
  state.timerStart = null;
  window.clearInterval(state.timerInterval);
  setTimerText("0:00");
};

const renderTimer = () => {
  if (!state.timerStart) return;
  const elapsed = Math.floor((Date.now() - state.timerStart) / 1000);
  const minutes = Math.floor(elapsed / 60);
  const seconds = String(elapsed % 60).padStart(2, "0");
  setTimerText(`${minutes}:${seconds}`);
};

const setTimerText = (text) => {
  elements.timer.textContent = text;
  elements.timerBox.classList.toggle("idle", text === "0:00");
};

// The server sends this page only for a robot that has answered.
renderPage();
