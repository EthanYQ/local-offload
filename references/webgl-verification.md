# Verifying Three.js / WebGL on the real GPU

If the debug Chrome falls back to SwiftShader (software), screenshots look plausible but hide GPU-only bugs. Confirm the renderer before judging any 3D output.

## 1. Chrome and the dev server

```bash
$WORK chrome-start     # no-op when healthy
$WORK svc-start        # no-op when the port already listens
$WORK chrome-gpu       # quick check of the browser: 0 hardware, 2 software
```

`chrome-gpu` does not see the app's own canvas: for a 3D page also run step 3.

## 2. Open the page

`list_pages`, then reuse the dev-server tab (`navigate_page { pageId, type: "reload" }`), or `new_page { url: "http://127.0.0.1:<port>", timeout: 60000 }` and `list_pages` for its `pageId`.

## 3. Ask WebGL which GPU it uses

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

| Result | Do this |
| --- | --- |
| `ANGLE (<vendor>, <GPU> … Direct3D11 …)`, `software: false` | Hardware GPU. Go on. A GPU model other than the one in the working side's machine notes ([user-files.md](user-files.md)) is worth a second look (laptop with two GPUs). |
| `renderer` contains `SwiftShader` | `$WORK chrome-restart`, re-check; still software: tell the user. |
| `webgl: false` | `$WORK chrome-restart`. |
| `canvases` empty or `[300,150]` | The app has not mounted its canvas or crashed: read the console. |

The app's own context (same renderer unless something is wrong):

```js
() => { const c = document.querySelector('canvas'); const gl = c && (c.getContext('webgl2') || c.getContext('webgl'));
  const ext = gl && gl.getExtension('WEBGL_debug_renderer_info');
  return gl ? gl.getParameter(ext ? ext.UNMASKED_RENDERER_WEBGL : gl.RENDERER) : null; }
```

## 4. Console

`list_console_messages { pageId }`. Failures:

- `[error]` entries, uncaught exceptions, `[vite] Internal server error`, failed imports (404/500 in `list_network_requests`).
- `Context Lost`, `CONTEXT_LOST_WEBGL`, `GL_OUT_OF_MEMORY`: `$WORK chrome-restart`, reopen, retest. If it recurs, the scene likely leaks GPU memory (undisposed geometries, textures, render targets).
- `THREE.WebGLProgram: Shader Error`: the log includes the GLSL line.

Noise: `[debug] [vite] connected`, the React DevTools hint, accessibility "issues".

## 5. Screenshot

`take_screenshot { pageId, filePath: "/tmp/<name>.jpeg" }` (the extension sets the format; files only under `/tmp`), then Read the file. Give animated scenes 2-3 s first; compare with the previous screenshot when checking a change.

## 6. Frame rate (optional)

Make the tab active first (`select_page { pageId }`, no `bringToFront`): background tabs run at ~1 fps.

```js
() => new Promise(r => { let n = 0; const t0 = performance.now();
  const f = () => (++n, performance.now() - t0 < 2000 ? requestAnimationFrame(f) : r({ fps: Math.round(n / 2) }));
  requestAnimationFrame(f); })
```

Deeper profiling: `performance_start_trace` / `performance_stop_trace`.
