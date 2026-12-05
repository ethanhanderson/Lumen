// Browser entry for the WebGPU reference render. The command in LumenEngine CLAUDE.md rewrites LIB to the fetched library.
import { createRendererFromJSON } from 'LIB/packages/core/dist/index.js'
import { getAllShaders } from 'LIB/packages/core/dist/registry.js'
window.__shaders = { createRendererFromJSON, getAllShaders }
