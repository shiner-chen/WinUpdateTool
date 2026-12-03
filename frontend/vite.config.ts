import { defineConfig } from 'vite'

export default defineConfig({
  resolve: { preserveSymlinks: true },
  build: {
    cssCodeSplit: false,
    sourcemap: false,
    rollupOptions: {
      input: 'src/diagnostic/main.tsx',
      output: {
        entryFileNames: 'diagnostic.js',
        assetFileNames: 'diagnostic[extname]',
        inlineDynamicImports: true,
      },
    },
  },
})
