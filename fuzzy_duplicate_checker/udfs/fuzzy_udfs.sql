-- =============================================================================
-- FILE:         fuzzy_udfs.sql
-- DESCRIPTION:  User‑defined functions that support approximate (fuzzy)
--               duplicate detection.
--               • levenshtein_similarity  – normalized edit‑distance score
--               • jaccard_similarity      – token set Jaccard similarity
--               
-- UPDATE:       2025‑08‑07  Added explicit JS type‑checking to jaccard_similarity
--               to guard against non‑string inputs (returns 0.0 if not strings).
-- LICENSE:      MIT
-- =============================================================================

-- 1) Normalized Levenshtein similarity using built‑in EDITDISTANCE
-- Returns a value in [0,1]:
--   1.0 => identical text
--   0.0 => maximally different (relative to length)
CREATE OR REPLACE FUNCTION levenshtein_similarity(
  s1 STRING,
  s2 STRING
)
RETURNS FLOAT
RETURNS NULL ON NULL INPUT
LANGUAGE SQL
COMMENT = 'Normalized Levenshtein similarity: 1 - (EDITDISTANCE / max length)'
AS
$$
  CASE
    WHEN GREATEST(LENGTH(s1), LENGTH(s2)) = 0 THEN 1.0
    ELSE 1 - (EDITDISTANCE(s1, s2) / GREATEST(LENGTH(s1), LENGTH(s2)))
  END
$$;

-- 2) Jaccard similarity of whitespace‑delimited tokens with type safety
-- Token example:
--   "John A Smith" -> {"john","a","smith"}
-- Similarity = |intersection| / |union|
CREATE OR REPLACE FUNCTION jaccard_similarity(
  s1 STRING,
  s2 STRING
)
RETURNS FLOAT
RETURNS NULL ON NULL INPUT
LANGUAGE JAVASCRIPT
COMMENT = 'Jaccard similarity: |intersection(tokens)| / |union(tokens)|'
AS
$$
  // ---------------------------------------------------------------
  // Type guard: ensure both inputs are strings; otherwise return 0.0
  // (the SQL signature is STRING, but this defensive check protects JS runtime paths)
  // ---------------------------------------------------------------
  if (typeof s1 !== 'string' || typeof s2 !== 'string') return 0.0;
  if (s1 === '' && s2 === '') return 1.0;
  if (s1 === '' || s2 === '') return 0.0;
  
  const tokens1 = new Set(s1.toLowerCase().split(/\s+/).filter(t => t.length > 0));
  const tokens2 = new Set(s2.toLowerCase().split(/\s+/).filter(t => t.length > 0));
  
  if (tokens1.size === 0 && tokens2.size === 0) return 1.0;
  if (tokens1.size === 0 || tokens2.size === 0) return 0.0;
  
  const intersection = new Set([...tokens1].filter(x => tokens2.has(x)));
  const union = new Set([...tokens1, ...tokens2]);
  
  return intersection.size / union.size;
$$;
