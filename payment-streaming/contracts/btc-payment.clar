;; Bitcoin Payment Streaming Protocol
;; Enables continuous BTC payments over time with withdrawal flexibility

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED (err u100))
(define-constant ERR_STREAM_NOT_FOUND (err u101))
(define-constant ERR_INSUFFICIENT_BALANCE (err u102))
(define-constant ERR_INVALID_PARAMS (err u103))
(define-constant ERR_STREAM_ENDED (err u104))
(define-constant ERR_STREAM_CANCELLED (err u105))
(define-constant ERR_NOTHING_TO_WITHDRAW (err u106))
(define-constant ERR_ALREADY_EXISTS (err u107))
(define-constant MIN_DURATION u1)
(define-constant MIN_AMOUNT u1000)

;; Data Variables
(define-data-var stream-nonce uint u0)
(define-data-var protocol-fee-percent uint u100) ;; 1% = 100 basis points
(define-data-var total-fees-collected uint u0)

;; Data Maps
(define-map streams
  uint
  {
    sender: principal,
    recipient: principal,
    total-amount: uint,
    amount-per-block: uint,
    start-block: uint,
    end-block: uint,
    withdrawn: uint,
    cancelled: bool,
    deposit: uint
  }
)

(define-map user-streams principal (list 100 uint))
(define-map recipient-streams principal (list 100 uint))

;; Read-only functions
(define-read-only (get-stream (stream-id uint))
  (map-get? streams stream-id)
)

(define-read-only (get-user-streams (user principal))
  (default-to (list) (map-get? user-streams user))
)

(define-read-only (get-recipient-streams (recipient principal))
  (default-to (list) (map-get? recipient-streams recipient))
)

(define-read-only (calculate-withdrawable (stream-id uint))
  (match (map-get? streams stream-id)
    stream
      (let (
        (current-block block-height)
        (elapsed-blocks (if (> current-block (get end-block stream))
                          (- (get end-block stream) (get start-block stream))
                          (if (> current-block (get start-block stream))
                            (- current-block (get start-block stream))
                            u0)))
        (earned (* elapsed-blocks (get amount-per-block stream)))
        (available (- earned (get withdrawn stream)))
      )
      (if (get cancelled stream)
        (ok (- (get deposit stream) (get withdrawn stream)))
        (ok available)))
    ERR_STREAM_NOT_FOUND
  )
)

(define-read-only (get-stream-status (stream-id uint))
  (match (map-get? streams stream-id)
    stream
      (ok {
        active: (and (>= block-height (get start-block stream))
                    (< block-height (get end-block stream))
                    (not (get cancelled stream))),
        progress: (if (>= block-height (get end-block stream))
                    u10000
                    (/ (* (- block-height (get start-block stream)) u10000)
                       (- (get end-block stream) (get start-block stream)))),
        withdrawn-percent: (/ (* (get withdrawn stream) u10000) (get total-amount stream))
      })
    ERR_STREAM_NOT_FOUND
  )
)

(define-read-only (get-protocol-fee)
  (var-get protocol-fee-percent)
)

(define-read-only (get-total-fees)
  (var-get total-fees-collected)
)

(define-read-only (get-next-stream-id)
  (var-get stream-nonce)
)

;; Private functions
(define-private (calculate-fee (amount uint))
  (/ (* amount (var-get protocol-fee-percent)) u10000)
)

(define-private (add-to-user-list (user principal) (stream-id uint))
  (let ((current-list (default-to (list) (map-get? user-streams user))))
    (map-set user-streams user (unwrap-panic (as-max-len? (append current-list stream-id) u100)))
  )
)

(define-private (add-to-recipient-list (recipient principal) (stream-id uint))
  (let ((current-list (default-to (list) (map-get? recipient-streams recipient))))
    (map-set recipient-streams recipient (unwrap-panic (as-max-len? (append current-list stream-id) u100)))
  )
)

;; Public functions
(define-public (create-stream (recipient principal) (total-amount uint) (duration uint))
  (let (
    (stream-id (var-get stream-nonce))
    (start-block block-height)
    (end-block (+ block-height duration))
    (fee (calculate-fee total-amount))
    (deposit-amount (+ total-amount fee))
    (amount-per-block (/ total-amount duration))
  )
  (asserts! (> duration MIN_DURATION) ERR_INVALID_PARAMS)
  (asserts! (>= total-amount MIN_AMOUNT) ERR_INVALID_PARAMS)
  (asserts! (not (is-eq recipient tx-sender)) ERR_INVALID_PARAMS)
  (asserts! (> amount-per-block u0) ERR_INVALID_PARAMS)
  
  (try! (stx-transfer? deposit-amount tx-sender (as-contract tx-sender)))
  
  (map-set streams stream-id {
    sender: tx-sender,
    recipient: recipient,
    total-amount: total-amount,
    amount-per-block: amount-per-block,
    start-block: start-block,
    end-block: end-block,
    withdrawn: u0,
    cancelled: false,
    deposit: total-amount
  })
  
  (add-to-user-list tx-sender stream-id)
  (add-to-recipient-list recipient stream-id)
  (var-set stream-nonce (+ stream-id u1))
  (var-set total-fees-collected (+ (var-get total-fees-collected) fee))
  
  (ok stream-id))
)

(define-public (withdraw (stream-id uint))
  (let (
    (stream (unwrap! (map-get? streams stream-id) ERR_STREAM_NOT_FOUND))
    (withdrawable-result (unwrap! (calculate-withdrawable stream-id) ERR_STREAM_NOT_FOUND))
  )
  (asserts! (is-eq tx-sender (get recipient stream)) ERR_UNAUTHORIZED)
  (asserts! (> withdrawable-result u0) ERR_NOTHING_TO_WITHDRAW)
  
  (try! (as-contract (stx-transfer? withdrawable-result tx-sender (get recipient stream))))
  
  (map-set streams stream-id (merge stream {
    withdrawn: (+ (get withdrawn stream) withdrawable-result)
  }))
  
  (ok withdrawable-result))
)

(define-public (cancel-stream (stream-id uint))
  (let (
    (stream (unwrap! (map-get? streams stream-id) ERR_STREAM_NOT_FOUND))
    (withdrawable-result (unwrap! (calculate-withdrawable stream-id) ERR_STREAM_NOT_FOUND))
    (refund (- (get deposit stream) (get withdrawn stream) withdrawable-result))
  )
  (asserts! (is-eq tx-sender (get sender stream)) ERR_UNAUTHORIZED)
  (asserts! (not (get cancelled stream)) ERR_STREAM_CANCELLED)
  (asserts! (< block-height (get end-block stream)) ERR_STREAM_ENDED)
  
  (if (> withdrawable-result u0)
    (try! (as-contract (stx-transfer? withdrawable-result tx-sender (get recipient stream))))
    true
  )
  
  (if (> refund u0)
    (try! (as-contract (stx-transfer? refund tx-sender (get sender stream))))
    true
  )
  
  (map-set streams stream-id (merge stream {
    cancelled: true,
    withdrawn: (+ (get withdrawn stream) withdrawable-result)
  }))
  
  (ok {withdrawn: withdrawable-result, refunded: refund}))
)

(define-public (batch-withdraw (stream-ids (list 20 uint)))
  (ok (map withdraw-single stream-ids))
)

(define-private (withdraw-single (stream-id uint))
  (match (withdraw stream-id)
    success success
    error u0
  )
)

(define-public (update-protocol-fee (new-fee uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_UNAUTHORIZED)
    (asserts! (<= new-fee u1000) ERR_INVALID_PARAMS) ;; Max 10%
    (var-set protocol-fee-percent new-fee)
    (ok true))
)

(define-public (withdraw-fees)
  (let ((fees (var-get total-fees-collected)))
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_UNAUTHORIZED)
    (asserts! (> fees u0) ERR_NOTHING_TO_WITHDRAW)
    (try! (as-contract (stx-transfer? fees tx-sender CONTRACT_OWNER)))
    (var-set total-fees-collected u0)
    (ok fees))
)

(define-public (top-up-stream (stream-id uint) (additional-amount uint))
  (let (
    (stream (unwrap! (map-get? streams stream-id) ERR_STREAM_NOT_FOUND))
    (fee (calculate-fee additional-amount))
    (total-deposit (+ additional-amount fee))
  )
  (asserts! (is-eq tx-sender (get sender stream)) ERR_UNAUTHORIZED)
  (asserts! (not (get cancelled stream)) ERR_STREAM_CANCELLED)
  (asserts! (>= additional-amount MIN_AMOUNT) ERR_INVALID_PARAMS)
  
  (try! (stx-transfer? total-deposit tx-sender (as-contract tx-sender)))
  
  (map-set streams stream-id (merge stream {
    total-amount: (+ (get total-amount stream) additional-amount),
    deposit: (+ (get deposit stream) additional-amount)
  }))
  
  (var-set total-fees-collected (+ (var-get total-fees-collected) fee))
  (ok true))
)