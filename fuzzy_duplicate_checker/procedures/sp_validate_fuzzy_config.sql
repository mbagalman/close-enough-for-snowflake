-- procedures/sp_validate_fuzzy_config.sql
-- Validates the fuzzy-config object for approximate duplicate detection
-- Expected config shape:
-- {
--   "blocking_columns": [ {"column":"LAST_NAME"}, ... ],
--   "compare_columns":  [ {"column":"FULL_NAME"}, ... ],
--   "threshold": 0.85,
--   "blocking_method": "HASH" | "SOUNDEX",
--   "sim_method": "JACCARD" | "LEVENSHTEIN",
--   "sample_percent": 1..100 (optional)
-- }

CREATE OR REPLACE PROCEDURE sp_validate_fuzzy_config(IN_CONFIG OBJECT)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Validates fuzzy configuration: blocking_columns, compare_columns arrays and threshold value.'
AS
$$
BEGIN
    -- This validator returns text instead of throwing, so callers can surface
    -- user-friendly feedback without failing the entire batch immediately.
    -- Check if config is NULL
    IF IN_CONFIG IS NULL THEN
        RETURN 'Config validation failed: Configuration object cannot be NULL.';
    END IF;

    -- Validate blocking_columns is a non-empty array
    IF NOT IS_ARRAY(IN_CONFIG:blocking_columns) THEN
        RETURN 'Config validation failed: blocking_columns must be an ARRAY.';
    END IF;
    IF ARRAY_SIZE(IN_CONFIG:blocking_columns) = 0 THEN
        RETURN 'Config validation failed: blocking_columns array cannot be empty.';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM TABLE(FLATTEN(INPUT => IN_CONFIG:blocking_columns)) c
         WHERE c.value:column IS NULL
            OR NOT REGEXP_LIKE(c.value:column::VARCHAR, '^[A-Za-z_][A-Za-z0-9_]*$')
    ) THEN
        RETURN 'Config validation failed: blocking_columns must contain objects like {"column":"VALID_NAME"}.';
    END IF;

    -- Validate compare_columns is a non-empty array
    IF NOT IS_ARRAY(IN_CONFIG:compare_columns) THEN
        RETURN 'Config validation failed: compare_columns must be an ARRAY.';
    END IF;
    IF ARRAY_SIZE(IN_CONFIG:compare_columns) = 0 THEN
        RETURN 'Config validation failed: compare_columns array cannot be empty.';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM TABLE(FLATTEN(INPUT => IN_CONFIG:compare_columns)) c
         WHERE c.value:column IS NULL
            OR NOT REGEXP_LIKE(c.value:column::VARCHAR, '^[A-Za-z_][A-Za-z0-9_]*$')
    ) THEN
        RETURN 'Config validation failed: compare_columns must contain objects like {"column":"VALID_NAME"}.';
    END IF;

    -- Validate threshold type and range
    IF IN_CONFIG:threshold IS NULL OR TRY_TO_DOUBLE(IN_CONFIG:threshold::VARCHAR) IS NULL THEN
        RETURN 'Config validation failed: threshold must be numeric.';
    END IF;
    IF IN_CONFIG:threshold::FLOAT <= 0 OR IN_CONFIG:threshold::FLOAT > 1 THEN
        RETURN 'Config validation failed: threshold must be between 0 and 1 (exclusive of 0, inclusive of 1).';
    END IF;

    -- Validate optional parameters if present
    IF IN_CONFIG:blocking_method IS NOT NULL AND UPPER(IN_CONFIG:blocking_method::VARCHAR) NOT IN ('HASH', 'SOUNDEX') THEN
        RETURN 'Config validation failed: blocking_method must be HASH or SOUNDEX.';
    END IF;
    
    IF IN_CONFIG:sim_method IS NOT NULL AND UPPER(IN_CONFIG:sim_method::VARCHAR) NOT IN ('JACCARD', 'LEVENSHTEIN') THEN
        RETURN 'Config validation failed: sim_method must be JACCARD or LEVENSHTEIN.';
    END IF;

    IF IN_CONFIG:sample_percent IS NOT NULL THEN
        IF TRY_TO_DOUBLE(IN_CONFIG:sample_percent::VARCHAR) IS NULL THEN
            RETURN 'Config validation failed: sample_percent must be numeric.';
        END IF;
        IF IN_CONFIG:sample_percent::FLOAT <= 0 OR IN_CONFIG:sample_percent::FLOAT > 100 THEN
            RETURN 'Config validation failed: sample_percent must be between 0 and 100 (exclusive of 0, inclusive of 100).';
        END IF;
    END IF;

    -- Column names are validated here for early feedback before main procedure execution
    RETURN 'VALID';
END;
$$;
