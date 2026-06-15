import { defineCollection, z } from "astro:content";

const changelog = defineCollection({
  type: "content",
  schema: z.object({
    title: z.string(),
    date: z.coerce.date(),
    phase: z.number().int().min(0).max(8),
    summary: z.string(),
    draft: z.boolean().default(false),
  }),
});

export const collections = { changelog };
