import { defineConfig } from 'vite'

export default defineConfig({
  resolve: { preserveSymlinks: true },
  build: {
    cssCodeSplit: false,
    sourcemap: false,
    rollupOptions: {
      input: 'src/main.ts',
      output: {
        entryFileNames: 'app.js',
        assetFileNames: 'app[extname]',
        inlineDynamicImports: true,
      },
    },
  },
})
