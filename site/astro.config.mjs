import { defineConfig } from "astro/config";
import tailwind from "@astrojs/tailwind";
import mdx from "@astrojs/mdx";

// https://astro.build/config
export default defineConfig({
  site: "https://scaliaven.github.io",
  base: "/Reviewer-2",
  trailingSlash: "never",
  integrations: [tailwind({ applyBaseStyles: false }), mdx()],
  build: {
    inlineStylesheets: "auto",
  },
  vite: {
    build: {
      cssCodeSplit: true,
    },
  },
});
