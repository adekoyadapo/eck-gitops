/// <reference types="vitest/config" />
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

const bridge = process.env.FLOW_BRIDGE_URL ?? 'http://127.0.0.1:8098';

export default defineConfig({
  base: './',
  plugins: [react()],
  build: {
    outDir: 'dist',
    emptyOutDir: true,
    assetsInlineLimit: 0,
    // Each illustrative replay is its own lazily loaded chunk of JSON (~1 MB raw, ~60 kB gzip).
    chunkSizeWarningLimit: 1400,
  },
  server: {
    port: 5173,
    proxy: {
      '/api': { target: bridge, changeOrigin: true },
    },
  },
  preview: {
    proxy: {
      '/api': { target: bridge, changeOrigin: true },
    },
  },
  test: {
    include: ['src/**/*.test.ts', 'scripts/**/*.test.ts'],
    environment: 'node',
  },
});
