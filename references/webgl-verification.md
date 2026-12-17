# Verifying Three.js / WebGL on the real GPU

The debug Chrome runs on the working side, in the user's Windows desktop session, so it should render
with the hardware GPU through ANGLE/Direct3D. If it was started from the SSH service
session (Session 0) or the GPU process crashed, Chrome silently falls back to
SwiftShader (software). Screenshots then look plausible but are slow, can differ in
precision, and hide GPU-only bugs. Confirm the renderer before judging any 3D output.

## 1. Make sure Chrome and Vite are up

```bash
WORK=~/.claude/skills/local-offload/reasoning/work-task.sh
$WORK chrome-start     # no-op when healthy
$WORK svc-start        # the dev service; no-op when its port already listens
```

## 2. Open the page with the MCP

- `list_pages`, then reuse the tab on `http://127.0.0.1:5173/` via
  `navigate_page { pageId, type: "reload" }`, or
- `new_page { url: "http://127.0.0.1:5173", timeout: 60000 }` (the first load after Vite
  starts compiles dependencies and can exceed the 10 s default), then `list_pages` for its
  `pageId`.

## 3. Ask WebGL which GPU it uses

Quick browser-level answer without the MCP: `$WORK chrome-gpu` (exit 0 hardware, 2
software; it probes a throwaway background tab). It does not tell you about the app's own
canvas, so for a 3D page also run the check below inside that page.

`evaluate_script { pageId, function: <below> }`:

```js
() => {
  const c = document.createElement('canvas');
  const gl = c.getContext('webgl2') || c.getContext('webgl');
  if (!gl) return { webgl: false };
  const ext = gl.getExtension('WEBGL_debug_renderer_info');
  const renderer = ext ? gl.getParameter(ext.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER);
  const vendor = ext ? gl.getParameter(ext.UNMASKED_VENDOR_WEBGL) : gl.getParameter(gl.VENDOR);
  return {
    webgl: gl instanceof WebGL2RenderingContext ? 2 : 1,
    vendor, renderer,
    software: /swiftshader|llvmpipe|software|basic render|microsoft basic/i.test(renderer),
    maxTextureSize: gl.getParameter(gl.MAX_TEXTURE_SIZE),
    canvases: [...document.querySelectorAll('canvas')].map(x => [x.width, x.height]),
  };
}
```

A probe canvas is used so the check does not depend on the app exposing its renderer.

| Result | Meaning |
| --- | --- |
| `renderer` like `ANGLE (<vendor>, <GPU model> … Direct3D11 …)`, `software: false` | Hardware GPU. Good. |
| `renderer` contains `SwiftShader` (`Google SwiftShader`, `ANGLE (Google, Vulkan … SwiftShader …)`) | Software fallback. `$WORK chrome-restart`, re-check; if still software, tell the user. |
| `webgl: false` | WebGL disabled or the GPU process is gone: `$WORK chrome-restart`. |
| `canvases` empty or `[300,150]` | The app has not mounted its canvas yet, or crashed: read console messages. |

The working side's machine notes may record the renderer string seen there before; a
different GPU model in `renderer` is worth a second look (an integrated GPU on a laptop
with two GPUs, for example).

To check the app's own renderer (react-three-fiber), the page must expose it, e.g.
`window.__r3f = gl` in development; `canvas.getContext()` on a canvas Three.js already owns
returns that same context, so this also works:
`() => { const gl = document.querySelector('canvas').getContext('webgl2'); return gl && gl.getParameter(gl.getExtension('WEBGL_debug_renderer_info').UNMASKED_RENDERER_WEBGL); }`

## 4. Console and errors

`list_console_messages { pageId }`. Treat as failures:

- `[error]` entries, uncaught exceptions, `[vite] Internal server error`, failed module
  imports (HTTP 404/500 in `list_network_requests`).
- `THREE.WebGLRenderer: Context Lost.`, `WebGL: CONTEXT_LOST_WEBGL`,
  `GL_OUT_OF_MEMORY` → `$WORK chrome-restart`, reopen the page, retest. If it recurs, the
  scene is likely leaking GPU memory (undisposed geometries/textures/render targets).
- Shader compile errors (`THREE.WebGLProgram: Shader Error`): the log includes the GLSL line.

`[debug] [vite] connected`, the React DevTools hint and accessibility "issues" are noise.

## 5. Screenshot

`take_screenshot { pageId, filePath: "/tmp/<name>.jpeg" }` writes the file on this host
(the server only writes under the OS temp directory by default) and keeps the image out of
the conversation; Read the file when you need to look. The extension follows the format,
so ask for `.jpeg`/`.png`/`.webp` explicitly. The server is configured for JPEG and a
maximum width of 1280 px to keep images small.

Give animated scenes a moment before the shot (`wait_for` text, or a 2-3 s pause), and
compare against the previous screenshot when you are checking a visual change.

## 6. Frame rate (optional)

```js
() => new Promise(r => { let n = 0; const t0 = performance.now();
  const f = () => (++n, performance.now() - t0 < 2000 ? requestAnimationFrame(f) : r({ fps: Math.round(n / 2) }));
  requestAnimationFrame(f); })
```

Background tabs are throttled to ~1 fps: make the tab the active one in its window first
(`select_page { pageId }`, without `bringToFront`: the window does not need focus to render). For deeper profiling use
`performance_start_trace` / `performance_stop_trace`.
