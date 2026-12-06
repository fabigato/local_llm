// image-combine: OpenClaw tool that conditions one ComfyUI Qwen edit
// run on two input images plus a prompt.
//
// No build step and no imports from the OpenClaw SDK: plain ESM on Node's own
// fetch/FormData/Blob.

import { randomUUID, randomInt } from "node:crypto";
import { mkdir, readFile, realpath, writeFile } from "node:fs/promises";
import path from "node:path";

const OPENCLAW_HOME = "/home/node/.openclaw";
// Inputs must come from inbound/generated media or the workspace, so the tool
// can't be used to read arbitrary files off the container.
const INPUT_ROOTS = [path.join(OPENCLAW_HOME, "media"), path.join(OPENCLAW_HOME, "workspace")];
const OUTPUT_DIR = path.join(OPENCLAW_HOME, "media", "tool-image-combine");

// Node IDs in qwen_edit_combine_api.json.
const NODE = { image1: "123", image2: "124", prompt: "132", sampler: "75", latent: "148", output: "77" };

const MIME_BY_EXT = { ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp" };

async function resolveInput(p, label) {
  if (typeof p !== "string" || !p.trim()) throw new Error(`${label} is required (a file path).`);
  let real;
  try {
    real = await realpath(path.resolve(OPENCLAW_HOME, "workspace", p.trim()));
  } catch {
    throw new Error(`${label} not found: ${p}`);
  }
  if (!INPUT_ROOTS.some((root) => real === root || real.startsWith(root + path.sep))) {
    throw new Error(`${label} must be under ${INPUT_ROOTS.join(" or ")}: ${p}`);
  }
  const mime = MIME_BY_EXT[path.extname(real).toLowerCase()];
  if (!mime) throw new Error(`${label} must be .png, .jpg, .jpeg or .webp: ${p}`);
  return { real, mime };
}

async function comfyFetch(baseUrl, route, init, signal) {
  const res = await fetch(`${baseUrl}${route}`, { ...init, signal });
  if (!res.ok) {
    const body = await res.text().catch(() => "");
    throw new Error(`ComfyUI ${init?.method ?? "GET"} ${route} failed: HTTP ${res.status} ${body.slice(0, 500)}`);
  }
  return res;
}

async function uploadImage(baseUrl, input, signal) {
  const buf = await readFile(input.real);
  const form = new FormData();
  form.append("image", new Blob([buf], { type: input.mime }), `combine-${randomUUID()}${path.extname(input.real)}`);
  form.append("type", "input");
  form.append("overwrite", "true");
  const res = await comfyFetch(baseUrl, "/upload/image", { method: "POST", body: form }, signal);
  const json = await res.json();
  return json.subfolder ? `${json.subfolder}/${json.name}` : json.name;
}

function sleep(ms, signal) {
  return new Promise((resolve, reject) => {
    const t = setTimeout(resolve, ms);
    signal?.addEventListener("abort", () => {
      clearTimeout(t);
      reject(new Error("aborted"));
    }, { once: true });
  });
}

async function runCombine(cfg, params, signal) {
  const baseUrl = String(cfg.baseUrl).replace(/\/+$/, "");
  const timeoutMs = Number(cfg.timeoutMs) || 1_500_000;
  const pollIntervalMs = Number(cfg.pollIntervalMs) || 3000;

  const prompt = String(params.prompt ?? "").trim();
  if (!prompt) throw new Error("prompt is required.");
  const [in1, in2] = await Promise.all([resolveInput(params.image1, "image1"), resolveInput(params.image2, "image2")]);

  const workflow = JSON.parse(await readFile(cfg.workflowPath, "utf8"));
  for (const id of Object.values(NODE)) {
    if (!workflow[id]) throw new Error(`workflow ${cfg.workflowPath} is missing node ${id}`);
  }

  const [name1, name2] = await Promise.all([uploadImage(baseUrl, in1, signal), uploadImage(baseUrl, in2, signal)]);
  workflow[NODE.image1].inputs.image = name1;
  workflow[NODE.image2].inputs.image = name2;
  workflow[NODE.prompt].inputs.prompt = prompt;
  // Fresh seed per run: the shared edit workflow's frozen seed makes repeats cache hits.
  const seed = Number.isInteger(params.seed) && params.seed >= 0 ? params.seed : randomInt(0, 2 ** 48 - 1);
  workflow[NODE.sampler].inputs.seed = seed;
  for (const dim of ["width", "height"]) {
    const v = params[dim];
    if (v !== undefined) {
      if (!Number.isInteger(v) || v < 256 || v > 2048) throw new Error(`${dim} must be an integer between 256 and 2048.`);
      workflow[NODE.latent].inputs[dim] = Math.round(v / 8) * 8;
    }
  }

  const submit = await comfyFetch(baseUrl, "/prompt", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ prompt: workflow, client_id: `openclaw-image-combine-${randomUUID()}` }),
  }, signal);
  const { prompt_id: promptId, node_errors: nodeErrors } = await submit.json();
  if (!promptId) throw new Error(`ComfyUI rejected the workflow: ${JSON.stringify(nodeErrors ?? {}).slice(0, 500)}`);

  const started = Date.now();
  let entry;
  while (true) {
    const res = await comfyFetch(baseUrl, `/history/${encodeURIComponent(promptId)}`, {}, signal);
    entry = (await res.json())[promptId];
    if (entry?.status?.status_str === "error") {
      const msg = (entry.status.messages ?? []).find(([kind]) => kind === "execution_error")?.[1];
      throw new Error(`ComfyUI job ${promptId} failed: ${msg?.exception_message ?? "unknown error"}`);
    }
    if (entry?.status?.completed || entry?.outputs?.[NODE.output]) break;
    if (Date.now() - started > timeoutMs) {
      throw new Error(`ComfyUI job ${promptId} still running after ${Math.round(timeoutMs / 1000)}s. It keeps running in ComfyUI; don't resubmit, check localhost:8188/queue.`);
    }
    await sleep(pollIntervalMs, signal);
  }

  const image = entry.outputs?.[NODE.output]?.images?.[0];
  if (!image) throw new Error(`ComfyUI job ${promptId} finished without an output image.`);
  const q = new URLSearchParams({ filename: image.filename, subfolder: image.subfolder ?? "", type: image.type ?? "output" });
  const view = await comfyFetch(baseUrl, `/view?${q}`, {}, signal);
  const buf = Buffer.from(await view.arrayBuffer());

  await mkdir(OUTPUT_DIR, { recursive: true });
  const outPath = path.join(OUTPUT_DIR, `combine---${randomUUID()}${path.extname(image.filename) || ".png"}`);
  await writeFile(outPath, buf);
  return { outPath, promptId, seed, seconds: Math.round((Date.now() - started) / 1000) };
}

const parameters = {
  type: "object",
  additionalProperties: false,
  required: ["image1", "image2", "prompt"],
  properties: {
    image1: { type: "string", description: "Path of the first source image, e.g. /home/node/.openclaw/media/inbound/<id>.jpg. The prompt calls it 'image 1'." },
    image2: { type: "string", description: "Path of the second source image. The prompt calls it 'image 2'." },
    prompt: { type: "string", description: "What the combined image should show, referring to the sources as 'image 1' and 'image 2'." },
    width: { type: "integer", description: "Optional output width in px (256-2048). Default 1080." },
    height: { type: "integer", description: "Optional output height in px (256-2048). Default 1920." },
    seed: { type: "integer", description: "Optional seed. Omit for a random one." },
  },
};

export default {
  id: "image-combine",
  name: "Image Combine",
  description: "Two-image combine through local ComfyUI.",
  register(api) {
    const cfg = api.pluginConfig ?? {};
    api.registerTool({
      name: "image_combine",
      label: "Image Combine",
      description:
        "Make one new image from TWO source images plus a prompt, on the local ComfyUI (Qwen edit, same model as image_generate edits). " +
        "Use it when the user sends two images and wants them combined. For zero or one image use image_generate instead. " +
        "Takes several minutes; call it once and wait, never resubmit while it runs.",
      parameters,
      async execute(_toolCallId, params, signal) {
        try {
          const r = await runCombine(cfg, params ?? {}, signal);
          api.logger?.info?.(`image-combine: done prompt_id=${r.promptId} seed=${r.seed} in ${r.seconds}s -> ${r.outPath}`);
          return {
            content: [{
              type: "text",
              text: `Combined image saved (seed ${r.seed}, ${r.seconds}s). To send it, put this line on its own line in your reply:\nMEDIA:${r.outPath}`,
            }],
            details: { path: r.outPath, seed: r.seed, promptId: r.promptId },
          };
        } catch (err) {
          api.logger?.warn?.(`image-combine: ${String(err?.message ?? err)}`);
          return { content: [{ type: "text", text: `image_combine failed: ${String(err?.message ?? err)}` }], isError: true };
        }
      },
    });
  },
};
