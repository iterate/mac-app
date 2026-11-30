// input.mjs: the job `input` of mind.mjs: one input of the person (Sources/VoiceMeetMac/MindInput.swift:
// ⌥⇧Space, a text and files) into a mind.
//
// The app sends `{ job: "input", input: <id>, folder }`. `<folder>/input.json` is the input:
// { id, text, at, files: [{ local, name, contentType }] }, where `local` is a file's path on this
// Mac. It goes on the connection of mind.mjs, as the person (the iterate CLI's own sign-in:
// `iterate login <mind>`; the Mac's key lends and does nothing else). Each file goes into the
// mind's files as /devices/<name>/inputs/<id>/<n>-<name> (upload.mjs). Then ONE event is appended
// to the context /devices/<name>:
//
//   device/input-submitted { id, text, at, files: [{ path, name, contentType, bytes }], kind?, capture?, context? }
//
// `context` is what was on the screen when the person pressed ⏎ (SpeakingContext.swift): `app`,
// `title`, `url`, `selection`, each a string, only those the Mac's sharing switches allow.
//
// `kind` says where it came from when it is not the bar: "dictation" (⏎ in a dictation kept on) or
// "scrawl" (⏎ in a capture that a dictation became, with `capture`, its id). With the idempotency key `device/input-submitted/<id>`: a second send of the same input (the
// answer of the first one was lost) adds no second event. That event is the whole contract: this
// job and the app know no agent and no backend. What a mind does with an input is its config.
//
// An input whose answer was lost is sent again with the same id. Just before its append the job
// writes `<folder>/sent.json`, the digest of the text and the files' bytes it sends. A send again
// with the same digest is the same input: its key is the same, and a conflict of it means the mind
// has it. A send again with another digest (the person changed the text or the files after the
// failure) may follow an event that the mind has: it goes as the id `<id>-<digest>`, under its
// own files, so it neither replaces the files of the event before nor is taken for it.
//
// It says { progress } (0 to 1, of the bytes), then { done: true } or { failed } (the reason, in
// words for the person). A send given up (no answer) is aborted: its PUTs end, and it appends
// nothing after that.
import { createHash } from "node:crypto";
import { createReadStream, existsSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pipeline } from "node:stream/promises";
import { putFile } from "./upload.mjs";

export const INPUT_SUBMITTED = "device/input-submitted";

/** A file's name in the mind: its own name with no slash, no control character and no leading dot,
 *  after its number, so that two files of one name both stay. */
export function mindFileName(index, name) {
  const safe = String(name)
    .replace(/[\u0000-\u001f\u007f/\\]/g, "_")
    .replace(/^\.+/, "")
    .slice(-120);
  return `${index + 1}-${safe || "file"}`;
}

/** The digest of what an input says: its text and each file's name, type and bytes; not its time. */
export async function digestOf(input) {
  const hash = createHash("sha256").update(JSON.stringify([String(input.text ?? ""), (input.files ?? []).map((file) => [file.name, file.contentType ?? ""])]));
  for (const file of input.files ?? []) {
    hash.update("\0");
    await pipeline(createReadStream(file.local), hash, { end: false });
  }
  return hash.digest("hex").slice(0, 16);
}

/**
 * Sends one input on `link` (mind.mjs), for the device `name`. `folder` keeps `sent.json` (above). It answers the event's payload, and
 * throws the reason when the input did not go. With no connection in `silentMs` it fails with the
 * reason the connection did not come; then a mind that does not answer is given up after
 * `silentMs` with no sign of life. A piece of a file that went is such a sign, so a long upload is
 * not cut.
 */
export async function sendInput({ input, name, link, folder, say = () => {}, silentMs = 60_000 }) {
  if (!/^[\w.-]+$/.test(String(input.id))) throw new Error("the input has no usable id");
  const digest = await digestOf(input);
  const marker = folder && join(folder, "sent.json");
  let sentBefore;
  try {
    sentBefore = marker && existsSync(marker) ? JSON.parse(readFileSync(marker, "utf8")).digest : undefined;
  } catch {}
  const id = sentBefore && sentBefore !== digest ? `${input.id}-${digest}` : input.id;
  const files = (input.files ?? []).map((file, index) => ({
    ...file,
    contentType: file.contentType || "application/octet-stream",
    path: `/devices/${name}/inputs/${id}/${mindFileName(index, file.name)}`,
    bytes: statSync(file.local).size,
  }));
  const total = files.reduce((sum, file) => sum + file.bytes, 0);
  const { itx, device } = await link.now(silentMs);
  let timer;
  let giveUp;
  const silent = new Promise((_, reject) => (giveUp = reject));
  // the end of every PUT of this send, and of its append, when it is given up
  const attempt = new AbortController();
  const alive = () => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      const error = new Error(`no answer from the mind in ${silentMs / 1000} s`);
      attempt.abort(error);
      giveUp(error);
    }, silentMs);
  };
  let sent = 0;
  let saidAt = 0;
  const progressed = (bytes) => {
    alive();
    sent += bytes;
    if (Date.now() - saidAt < 100) return;
    saidAt = Date.now();
    say({ progress: total ? Math.min(sent / total, 1) : 1 });
  };
  const send = async () => {
    await Promise.all(
      files.map((file) =>
        putFile({ r2: itx.r2, key: file.path.slice(1), path: file.local, contentType: file.contentType, said: progressed, signal: attempt.signal }).catch(
          (error) => {
            throw new Error(`${file.name} did not go up: ${String(error?.message ?? error)}`);
          },
        ),
      ),
    );
    attempt.signal.throwIfAborted();
    const payload = {
      id,
      text: String(input.text ?? ""),
      at: input.at,
      files: files.map(({ path, name, contentType, bytes }) => ({ path, name, contentType, bytes })),
      ...(typeof input.kind === "string" && /^[a-z-]{1,20}$/.test(input.kind) ? { kind: input.kind } : {}),
      ...(typeof input.capture === "string" && /^[\w.-]{1,80}$/.test(input.capture) ? { capture: input.capture } : {}),
      ...(contextOf(input.context) ? { context: contextOf(input.context) } : {}),
    };
    if (marker && !sentBefore) writeFileSync(marker, JSON.stringify({ digest }));
    try {
      await device.append({ type: INPUT_SUBMITTED, payload, idempotencyKey: `${INPUT_SUBMITTED}/${id}` });
    } catch (error) {
      // the mind has this input's event already: an earlier send whose answer was lost
      if (error?.code !== "IDEMPOTENCY_CONFLICT") throw error;
    }
    return payload;
  };
  alive();
  try {
    return await Promise.race([send(), silent]);
  } catch (error) {
    // a PUT that failed ends the others
    attempt.abort(error);
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

/** The context of an input: its string fields only, each bounded. Null when it has none. */
export function contextOf(value) {
  if (!value || typeof value !== "object") return null;
  const context = {};
  for (const [key, most] of [["app", 200], ["title", 200], ["url", 2000], ["selection", 2000]])
    if (typeof value[key] === "string" && value[key].trim()) context[key] = value[key].slice(0, most);
  return Object.keys(context).length ? context : null;
}

/** Where the mind writes what became of each input (the iterate mind's inputs.ts). */
export const INPUTS = "/inputs";
export const ROUTED = "input/routed";
const REPLY = /(^|\/)agent-ui\/message-sent$/;

/** The offset just after the newest event of `context`: what is read from there on is new. */
export async function headOf(context) {
  let after = 0;
  for (let pages = 0; pages < 200; pages += 1) {
    const page = await context.readEvents(after, 500);
    if (page.atHead || page.scannedThroughOffset <= after) return Math.max(after, page.scannedThroughOffset);
    after = page.scannedThroughOffset;
  }
  return after;
}

/** The first event after `after` on `context` that `matches`, read again every `every` ms for at
 *  most `ms`; null when none came. Each page is copied: an event of a page is a handle until then. */
async function firstAfter(context, after, matches, { ms, every, sleep, now }) {
  const until = now() + ms;
  for (;;) {
    const page = await context.readEvents(after, 500);
    for (const event of JSON.parse(JSON.stringify(page.events ?? []))) if (matches(event)) return event;
    after = Math.max(after, page.scannedThroughOffset ?? after);
    if (!page.atHead) continue;
    if (now() >= until) return null;
    await sleep(every);
  }
}

/**
 * What became of input `id` of device `name`, said to the app: `{ routed: { how, to, toTitle,
 * link } }` when the mind decided (the `input/routed` fact on /inputs after `inputsAfter`), then
 * `{ reply: { text, link } }` with the start of the agent's first answer after that, then
 * `{ watched: true }`. A step that does not come in its time ends the watch with what was said.
 * The link is the mind's own (`itx.config.dashLink`), never built here.
 */
export async function watchFate({ itx, name, id, inputsAfter, say, routedMs = 30_000, replyMs = 180_000, every = 1_000, sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms)), now = Date.now }) {
  try {
    const fact = await firstAfter(itx.cd(INPUTS), inputsAfter, (event) => event?.type === ROUTED && event.payload?.device === name && event.payload?.input === id, { ms: routedMs, every, sleep, now });
    if (!fact) return;
    const { how, to, toTitle } = fact.payload;
    // a mind with no Dash link for it: the pill says where it went, and opens nothing
    const link = await (async () => String(await itx.config.dashLink({ view: "agent", contextPath: to })))().catch(() => null);
    say({ routed: { how, to, toTitle: toTitle ?? null, link } });
    const agent = itx.cd(to);
    // a new agent's whole log is its answer to this input; a forwarded one's from now
    const from = how === "started" ? 0 : await headOf(agent);
    const reply = await firstAfter(agent, from, (event) => REPLY.test(String(event?.type)) && typeof event.payload?.message === "string", { ms: replyMs, every, sleep, now });
    if (reply) say({ reply: { text: reply.payload.message.replace(/\s+/g, " ").trim().slice(0, 300), link } });
  } catch (error) {
    say({ watchFailed: String(error?.message ?? error).slice(0, 200) });
  } finally {
    say({ watched: true });
  }
}

/** The line `{ input, folder, watch? }` of the app: the input of `<folder>/input.json`, then `done`
 *  or `failed`; with `watch`, then what became of it (`watchFate`). */
export async function inputJob({ line, name, link, say }) {
  let sent;
  let inputsAfter = 0;
  try {
    const input = JSON.parse(readFileSync(join(line.folder, "input.json"), "utf8"));
    // the end of /inputs before the event: the decision about it comes after
    if (line.watch) inputsAfter = await headOf((await link.now(60_000)).itx.cd(INPUTS)).catch(() => 0);
    sent = await sendInput({ input, name, link, folder: line.folder, say });
    say({ done: true });
  } catch (error) {
    return say({ failed: String(error?.message ?? error).slice(0, 300) });
  }
  if (line.watch) await watchFate({ itx: (await link.now(60_000)).itx, name, id: sent.id, inputsAfter, say });
}
