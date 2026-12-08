import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    include: ['firefox-extension/test/**/*.test.js', 'shared/**/*.test.js'],
    environment: 'jsdom'
  }
});
