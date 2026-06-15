import rss from "@astrojs/rss";
import { getCollection } from "astro:content";
import type { APIContext } from "astro";

export async function GET(context: APIContext) {
  const entries = (await getCollection("changelog", (entry) => !entry.data.draft))
    .sort((a, b) => b.data.date.valueOf() - a.data.date.valueOf())
    .slice(0, 20);

  const base = import.meta.env.BASE_URL.replace(/\/$/, "");
  const origin = (context.site ?? new URL("https://scaliaven.github.io")).toString().replace(/\/$/, "");
  const siteRoot = `${origin}${base}`;

  return rss({
    title: "Reviewer 2 changelog",
    description: "Phase milestones and release notes.",
    site: siteRoot,
    trailingSlash: false,
    items: entries.map((entry) => ({
      title: entry.data.title,
      pubDate: entry.data.date,
      description: entry.data.summary,
      link: `${siteRoot}/changelog#${entry.slug}`,
    })),
  });
}
