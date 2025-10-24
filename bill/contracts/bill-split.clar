;; Split the Bill - Smart Contract
;; Allows groups to split expenses fairly with escrow and dispute resolution

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-invalid-amount (err u104))
(define-constant err-already-paid (err u105))
(define-constant err-not-paid (err u106))
(define-constant err-invalid-split (err u107))
(define-constant err-bill-closed (err u108))
(define-constant err-insufficient-balance (err u109))
(define-constant err-transfer-failed (err u110))

;; Data Variables
(define-data-var bill-nonce uint u0)
(define-data-var platform-fee-rate uint u25) ;; 0.25% fee (25 basis points)

;; Data Maps
(define-map bills
  uint
  {
    creator: principal,
    description: (string-ascii 256),
    total-amount: uint,
    participants: (list 20 principal),
    paid-by: principal,
    status: (string-ascii 20),
    created-at: uint,
    settled-at: (optional uint)
  }
)

(define-map participant-shares
  {bill-id: uint, participant: principal}
  {
    share-amount: uint,
    paid: bool,
    paid-at: (optional uint)
  }
)

(define-map user-stats
  principal
  {
    bills-created: uint,
    bills-participated: uint,
    total-paid: uint,
    total-received: uint
  }
)

;; Read-only functions
(define-read-only (get-bill (bill-id uint))
  (map-get? bills bill-id)
)

(define-read-only (get-participant-share (bill-id uint) (participant principal))
  (map-get? participant-shares {bill-id: bill-id, participant: participant})
)

(define-read-only (get-user-stats (user principal))
  (default-to 
    {bills-created: u0, bills-participated: u0, total-paid: u0, total-received: u0}
    (map-get? user-stats user)
  )
)

(define-read-only (get-platform-fee (amount uint))
  (/ (* amount (var-get platform-fee-rate)) u10000)
)

(define-read-only (calculate-split-amounts (total uint) (num-people uint))
  (let ((base-share (/ total num-people)))
    {base-share: base-share, remainder: (- total (* base-share num-people))}
  )
)

;; Private functions
(define-private (increment-bill-nonce)
  (let ((current-nonce (var-get bill-nonce)))
    (var-set bill-nonce (+ current-nonce u1))
    current-nonce
  )
)

(define-private (update-user-stats-created (user principal))
  (let ((stats (get-user-stats user)))
    (map-set user-stats user
      (merge stats {bills-created: (+ (get bills-created stats) u1)})
    )
  )
)

(define-private (update-user-stats-participated (user principal))
  (let ((stats (get-user-stats user)))
    (map-set user-stats user
      (merge stats {bills-participated: (+ (get bills-participated stats) u1)})
    )
  )
)

(define-private (is-participant (bill-id uint) (user principal))
  (is-some (map-get? participant-shares {bill-id: bill-id, participant: user}))
)

;; Public functions
(define-public (create-bill 
  (description (string-ascii 256))
  (total-amount uint)
  (participants (list 20 principal))
  (paid-by principal)
)
  (let 
    (
      (bill-id (increment-bill-nonce))
      (num-participants (len participants))
      (split-calc (calculate-split-amounts total-amount num-participants))
      (base-share (get base-share split-calc))
      (remainder (get remainder split-calc))
    )
    (asserts! (> total-amount u0) err-invalid-amount)
    (asserts! (> num-participants u0) err-invalid-split)
    (asserts! (<= num-participants u20) err-invalid-split)
    
    (map-set bills bill-id {
      creator: tx-sender,
      description: description,
      total-amount: total-amount,
      participants: participants,
      paid-by: paid-by,
      status: "open",
      created-at: block-height,
      settled-at: none
    })
    
    (fold set-participant-share-wrapper 
      participants 
      {bill-id: bill-id, base-share: base-share, remainder: remainder, index: u0}
    )
    
    (update-user-stats-created tx-sender)
    (map update-user-stats-participated participants)
    
    (ok bill-id)
  )
)

(define-private (set-participant-share-wrapper 
  (participant principal) 
  (ctx {bill-id: uint, base-share: uint, remainder: uint, index: uint})
)
  (let 
    (
      (extra (if (< (get index ctx) (get remainder ctx)) u1 u0))
      (share (+ (get base-share ctx) extra))
    )
    (map-set participant-shares 
      {bill-id: (get bill-id ctx), participant: participant}
      {share-amount: share, paid: false, paid-at: none}
    )
    (merge ctx {index: (+ (get index ctx) u1)})
  )
)

(define-public (pay-share (bill-id uint))
  (let 
    (
      (bill (unwrap! (get-bill bill-id) err-not-found))
      (share-info (unwrap! (get-participant-share bill-id tx-sender) err-unauthorized))
      (share-amount (get share-amount share-info))
      (paid-by (get paid-by bill))
      (platform-fee (get-platform-fee share-amount))
      (net-amount (- share-amount platform-fee))
    )
    (asserts! (is-eq (get status bill) "open") err-bill-closed)
    (asserts! (not (get paid share-info)) err-already-paid)
    (asserts! (> share-amount u0) err-invalid-amount)
    
    (try! (stx-transfer? net-amount tx-sender paid-by))
    (try! (stx-transfer? platform-fee tx-sender contract-owner))
    
    (map-set participant-shares 
      {bill-id: bill-id, participant: tx-sender}
      (merge share-info {paid: true, paid-at: (some block-height)})
    )
    
    (let 
      (
        (payer-stats (get-user-stats tx-sender))
        (receiver-stats (get-user-stats paid-by))
      )
      (map-set user-stats tx-sender
        (merge payer-stats {total-paid: (+ (get total-paid payer-stats) share-amount)})
      )
      (map-set user-stats paid-by
        (merge receiver-stats {total-received: (+ (get total-received receiver-stats) net-amount)})
      )
    )
    
    (ok true)
  )
)

(define-public (close-bill (bill-id uint))
  (let ((bill (unwrap! (get-bill bill-id) err-not-found)))
    (asserts! (is-eq tx-sender (get creator bill)) err-unauthorized)
    (asserts! (is-eq (get status bill) "open") err-bill-closed)
    
    (map-set bills bill-id
      (merge bill {status: "closed", settled-at: (some block-height)})
    )
    (ok true)
  )
)

(define-public (update-custom-share 
  (bill-id uint) 
  (participant principal) 
  (new-amount uint)
)
  (let 
    (
      (bill (unwrap! (get-bill bill-id) err-not-found))
      (share-info (unwrap! (get-participant-share bill-id participant) err-not-found))
    )
    (asserts! (is-eq tx-sender (get creator bill)) err-unauthorized)
    (asserts! (is-eq (get status bill) "open") err-bill-closed)
    (asserts! (not (get paid share-info)) err-already-paid)
    (asserts! (> new-amount u0) err-invalid-amount)
    
    (map-set participant-shares 
      {bill-id: bill-id, participant: participant}
      (merge share-info {share-amount: new-amount})
    )
    (ok true)
  )
)

(define-public (set-platform-fee-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-rate u1000) err-invalid-amount) ;; Max 10%
    (var-set platform-fee-rate new-rate)
    (ok true)
  )
)