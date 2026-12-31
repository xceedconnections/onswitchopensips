-- Per-trunk STIR/SHAKEN. 0 = do not sign or forward a PASSporT, even if the SIP user has a certificate.

SET @db := DATABASE();
SET @sql := (
  SELECT IF(
    COUNT(*) = 0,
    'ALTER TABLE carrier_trunks ADD COLUMN send_stir TINYINT(1) NOT NULL DEFAULT 0 AFTER qualify',
    'SELECT 1'
  )
  FROM information_schema.COLUMNS
  WHERE TABLE_SCHEMA = @db AND TABLE_NAME = 'carrier_trunks' AND COLUMN_NAME = 'send_stir'
);
PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
