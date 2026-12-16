/* fast pools_pool_id on upstream 7.0.1 (incl. #366 retirement + #370 cert order fixes):
 * pool-scoped live stake; live_size denominator from epoch_stake (no full-ledger live-stake scan). */
WITH current_epoch AS (
  SELECT b.epoch_no AS "epoch_no"
  FROM block b
  ORDER BY b.id DESC
  LIMIT 1
), retired_at AS (
  -- the epoch at which this pool's last retirement took effect
  SELECT MAX(pr.retiring_epoch) AS "epoch_no"
  FROM pool_retire pr
    JOIN pool_hash ph ON (ph.id = pr.hash_id)
  WHERE ph.view = $1
    AND pr.retiring_epoch <= (SELECT epoch_no FROM current_epoch)
    AND NOT EXISTS (
      SELECT 1
      FROM (
          SELECT pu.registered_tx_id AS "tx_id", pu.cert_index
          FROM pool_update pu
          WHERE pu.hash_id = pr.hash_id
          UNION ALL
          SELECT pr_next.announced_tx_id, pr_next.cert_index
          FROM pool_retire pr_next
          WHERE pr_next.hash_id = pr.hash_id
        ) cert
        JOIN tx ON (tx.id = cert.tx_id)
        JOIN block b ON (b.id = tx.block_id)
      WHERE ROW(cert.tx_id, cert.cert_index) > ROW(pr.announced_tx_id, pr.cert_index)
        AND b.epoch_no < pr.retiring_epoch
    )
), queried_pool AS (
  SELECT MAX(pu.id) AS "update_id", ph.id AS "pool_id"
  FROM pool_update pu
    JOIN pool_hash ph ON (ph.id = pu.hash_id)
  WHERE ph.view = $1
  GROUP BY ph.id
), queried_stake AS (
  SELECT COALESCE(SUM(es.amount), 0) AS "amount",
    COALESCE(SUM(CASE WHEN ph.view = $1 THEN es.amount ELSE 0 END), 0) AS "amount_pool"
  FROM epoch_stake es
    JOIN pool_hash ph ON (ph.id = es.pool_id)
  WHERE es.epoch_no = (SELECT epoch_no FROM current_epoch)
), total_supply AS (
  SELECT 45000000000000000 - reserves
  FROM ada_pots
  ORDER BY epoch_no desc
  LIMIT 1
), queried_addr AS (
  SELECT id
  FROM (
      SELECT DISTINCT sa.id
      FROM pool_update pu
        JOIN pool_hash ph ON (ph.id = pu.hash_id)
        JOIN pool_owner po ON (po.pool_update_id = pu.id)
        JOIN stake_address sa ON (sa.id = po.addr_id)
        JOIN delegation d ON (d.addr_id = sa.id)
      WHERE ph.view = $1
        AND po.pool_update_id = (SELECT MAX(id) FROM pool_update WHERE hash_id = pu.hash_id)
        AND d.pool_hash_id = ph.id
        AND d.tx_id = (SELECT MAX(tx_id) FROM delegation WHERE addr_id = sa.id)
        AND NOT EXISTS (
          SELECT 1
          FROM stake_deregistration sd
          WHERE sd.addr_id = d.addr_id
            AND ROW(sd.tx_id, sd.cert_index) > ROW(d.tx_id, d.cert_index)
        )
        AND (
          (SELECT epoch_no FROM retired_at) IS NULL
          OR d.active_epoch_no >= (SELECT epoch_no FROM retired_at) + 2
        )
    ) AS addresses
), pool_accounts AS (
  SELECT d.addr_id AS "stake_address_id"
  FROM delegation d
    JOIN pool_hash ph ON (ph.id = d.pool_hash_id)
  WHERE ph.view = $1
    AND d.id = (SELECT MAX(id) FROM delegation WHERE addr_id = d.addr_id)
    AND NOT EXISTS (
      SELECT 1
      FROM stake_deregistration sd
      WHERE sd.addr_id = d.addr_id
        AND ROW(sd.tx_id, sd.cert_index) > ROW(d.tx_id, d.cert_index)
    )
    AND (
      (SELECT epoch_no FROM retired_at) IS NULL
      OR d.active_epoch_no >= (SELECT epoch_no FROM retired_at) + 2
    )
), pool_amounts AS (
  SELECT COALESCE(SUM(txo.value), 0) AS "amounts"
  FROM pool_accounts pa
    JOIN tx_out txo ON (txo.stake_address_id = pa.stake_address_id)
    LEFT JOIN tx_in txi ON (txo.tx_id = txi.tx_out_id) AND (txo.index = txi.tx_out_index)
  WHERE txi IS NULL
), pool_rewards AS (
  SELECT COALESCE(SUM(r.amount), 0) AS "amount_rewards"
  FROM pool_accounts pa
    JOIN reward r ON (r.addr_id = pa.stake_address_id)
  WHERE r.spendable_epoch <= (SELECT epoch_no FROM current_epoch)
), pool_instant_rewards AS (
  SELECT COALESCE(SUM(rr.amount), 0) AS "amount_instant_rewards"
  FROM pool_accounts pa
    JOIN reward_rest rr ON (rr.addr_id = pa.stake_address_id)
  WHERE rr.spendable_epoch <= (SELECT epoch_no FROM current_epoch)
), pool_withdrawal AS (
  SELECT COALESCE(SUM(w.amount), 0) AS "amount_withdrawals"
  FROM pool_accounts pa
    JOIN withdrawal w ON (w.addr_id = pa.stake_address_id)
), live_stake_queried_pool_sum AS (
  SELECT (
      (SELECT amounts FROM pool_amounts)
    + (SELECT amount_rewards FROM pool_rewards)
    + (SELECT amount_instant_rewards FROM pool_instant_rewards)
    - (SELECT amount_withdrawals FROM pool_withdrawal)
  ) AS "live_stake_pool"
), calidus_metadata_raw AS (
  SELECT pool_hash_raw,
    CASE
      WHEN pub_key = '0000000000000000000000000000000000000000000000000000000000000000'
      THEN NULL
      ELSE JSON_BUILD_OBJECT(
        'id', cardano.bech32_encode('calidus', E'\\xa1' || cardano.blake2b_hash(DECODE(pub_key, 'hex'), 28)),
        'pub_key', pub_key, 'nonce', nonce, 'tx_hash', ENCODE(tx_hash, 'hex'),
        'epoch', epoch_no, 'block_height', block_no, 'block_time', block_time
      )::TEXT
    END AS calidus_key
  FROM (
      SELECT DECODE(SUBSTRING((tm.json->'1'->'1'->>1) FROM 3), 'hex') AS pool_hash_raw,
        SUBSTRING((tm.json->'1'->>'7') FROM 3) AS pub_key,
        (tm.json->'1'->>'4')::bigint AS nonce,
        tm.json, tx.hash as tx_hash, b.epoch_no, b.block_no,
        safe_verify_cip88_pool_key_registration(tm.bytes) AS is_valid,
        EXTRACT(EPOCH FROM b.time)::integer AS block_time
      FROM tx_metadata tm
        JOIN tx ON (tm.tx_id = tx.id)
        JOIN block b ON (tx.block_id = b.id)
      WHERE key = 867
        AND (tm.json->>'0') IN ('2','3')
        AND (tm.json->'1'->'1'->>0) = '1'
        AND (tm.json->'1'->'3'->>0) = '2'
        AND LENGTH(SUBSTRING((tm.json->'1'->>'7') FROM 3)) = 64
        AND EXISTS (
          SELECT 1 FROM pool_hash ph
          WHERE ph.view = $1 AND ph.hash_raw = DECODE(SUBSTRING((tm.json->'1'->'1'->>1) FROM 3), 'hex')
        )
    ) sub
  WHERE is_valid
  ORDER BY nonce DESC
  LIMIT 1
)
SELECT ph.view AS "pool_id",
  encode(ph.hash_raw, 'hex') AS "hex",
  encode(pu.vrf_key_hash, 'hex') AS "vrf_key",
  (
    SELECT COUNT(*) FROM block b
      JOIN slot_leader sl ON (sl.id = b.slot_leader_id)
      JOIN pool_hash ph ON (ph.id = sl.pool_hash_id)
    WHERE ph.view = $1
  ) AS "blocks_minted",
  (
    SELECT COUNT(*) FROM block b
      JOIN slot_leader sl ON (sl.id = b.slot_leader_id)
      JOIN pool_hash ph ON (ph.id = sl.pool_hash_id)
    WHERE ph.view = $1 AND b.epoch_no = (SELECT epoch_no FROM current_epoch)
  ) AS "blocks_epoch",
  (SELECT amount_pool FROM queried_stake)::TEXT AS "active_stake",
  (
    (SELECT amount_pool FROM queried_stake) / NULLIF((SELECT amount FROM queried_stake), 0)
  )::FLOAT AS "active_size",
  (SELECT live_stake_pool FROM live_stake_queried_pool_sum)::TEXT AS "live_stake",
  (
    (SELECT live_stake_pool FROM live_stake_queried_pool_sum)
    / NULLIF((SELECT amount FROM queried_stake), 0)
  )::FLOAT AS "live_size",
  (
    COALESCE(
      (SELECT live_stake_pool FROM live_stake_queried_pool_sum)
      / NULLIF((SELECT * FROM total_supply) / (SELECT optimal_pool_count FROM epoch_param ORDER BY epoch_no DESC LIMIT 1), 0),
      0
    )
  )::FLOAT AS "live_saturation",
  (SELECT COUNT(*) FROM pool_accounts) AS "live_delegators",
  pu.pledge::TEXT AS "declared_pledge",
  (
    SELECT COALESCE((amount + rewards_minus_withdrawals), 0)
    FROM (
      SELECT (
          SELECT COALESCE(SUM(txo.value), 0)
          FROM tx_out txo
            LEFT JOIN tx_in txi ON (txo.tx_id = txi.tx_out_id) AND (txo.index = txi.tx_out_index)
          WHERE txi IS NULL AND txo.stake_address_id IN (SELECT * FROM queried_addr)
        ) AS "amount",
        (
          COALESCE((SELECT SUM(amount) FROM reward WHERE (addr_id IN (SELECT * FROM queried_addr)) AND spendable_epoch <= (SELECT epoch_no FROM current_epoch)), 0)
        + COALESCE((SELECT SUM(amount) FROM reward_rest WHERE (addr_id IN (SELECT * FROM queried_addr)) AND spendable_epoch <= (SELECT epoch_no FROM current_epoch)), 0)
        - COALESCE((SELECT SUM(amount) FROM withdrawal WHERE (addr_id IN (SELECT * FROM queried_addr))), 0)
        ) AS "rewards_minus_withdrawals"
    ) AS temppledge
  )::TEXT AS "live_pledge",
  pu.margin AS "margin_cost",
  pu.fixed_cost::TEXT AS "fixed_cost",
  sa.view AS "reward_account",
  ARRAY (
    SELECT sa.view
    FROM pool_owner po
      JOIN pool_update pu ON (pu.id = po.pool_update_id)
      JOIN stake_address sa ON (sa.id = po.addr_id)
      JOIN pool_hash ph ON (ph.id = pu.hash_id)
    WHERE ph.view = $1 AND pu.id = (SELECT update_id FROM queried_pool)
    GROUP BY po.id, sa.view
  ) AS "owners",
  ARRAY (
    SELECT encode(HASH, 'hex')
    FROM tx
      JOIN pool_update pu ON (pu.registered_tx_id = tx.id)
      JOIN pool_hash ph ON (ph.id = pu.hash_id)
    WHERE ph.view = $1
    ORDER BY tx.id
  ) AS "registration",
  ARRAY (
    SELECT encode(HASH, 'hex')
    FROM tx
      JOIN pool_retire pr ON (pr.announced_tx_id = tx.id)
      JOIN pool_hash ph ON (ph.id = pr.hash_id)
    WHERE ph.view = $1
    ORDER BY tx.id
  ) AS "retirement",
  COALESCE(cmr.calidus_key::json, NULL) AS "calidus_key"
FROM pool_hash ph
  JOIN pool_update pu ON (pu.hash_id = ph.id)
  LEFT JOIN stake_address sa ON (sa.id = pu.reward_addr_id)
  LEFT JOIN calidus_metadata_raw cmr ON (cmr.pool_hash_raw = ph.hash_raw)
WHERE ph.view = $1
  AND pu.registered_tx_id = (
    SELECT MAX(registered_tx_id) FROM pool_update WHERE hash_id = pu.hash_id
  )
GROUP BY pu.vrf_key_hash, pu.pledge, pu.margin, pu.fixed_cost, sa.view, ph.id, cmr.calidus_key
ORDER BY ph.id