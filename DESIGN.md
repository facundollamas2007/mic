# Design

**Direction (2026-12-29): native Apple.** The app should look like it came with the iPhone. It is opened for seconds, to
check that it is recording or to look something up, so familiarity is worth more than personality.

- **Components:** system ones only (`List`, `NavigationStack`, `TabView`, `Label`, `ContentUnavailableView`). A custom
  component needs a reason that no system one covers.
- **Liquid Glass:** only on controls and bars, as iOS 27 applies it. Never on transcripts or data.
- **Type:** San Francisco through text styles, never fixed sizes, so Dynamic Type works.
- **Color:** system semantic colors, light and dark. Accent is the system default. Red is reserved for recording,
  orange for a recording that needs attention. State is never told by color alone: always symbol plus text.
- **Spacing and corners:** the ones the system gives; no hand-made cards or shadows.
- **Speakers:** each person keeps one system color across the app; "Usted" is always the accent color.
- **Texts:** Spanish, formal and impersonal. Short labels, sentence case, no exclamation marks.
