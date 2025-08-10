;; Payment Status Tracking and Dispute Resolution System


;; ===== CONSTANTS =====
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-status (err u103))
(define-constant err-already-exists (err u104))
(define-constant err-insufficient-funds (err u105))
(define-constant err-dispute-expired (err u106))
(define-constant err-invalid-dispute-status (err u107))

;; Payment statuses
(define-constant status-pending u0)
(define-constant status-completed u1)
(define-constant status-failed u2)
(define-constant status-cancelled u3)
(define-constant status-disputed u4)
(define-constant status-refunded u5)

;; Dispute statuses
(define-constant dispute-open u0)
(define-constant dispute-investigating u1)
(define-constant dispute-resolved-favor-payer u2)
(define-constant dispute-resolved-favor-payee u3)
(define-constant dispute-dismissed u4)

;; ===== DATA VARIABLES =====
(define-data-var next-payment-id uint u1)
(define-data-var next-dispute-id uint u1)
(define-data-var dispute-fee uint u1000000) ;; 1 STX in microSTX
(define-data-var dispute-timeout uint u144) ;; 144 transactions (~24 hours estimate)
(define-data-var transaction-counter uint u0) ;; Custom transaction counter

;; ===== DATA STRUCTURES =====

;; Payment structure
(define-map payments
  { payment-id: uint }
  {
    payer: principal,
    payee: principal,
    amount: uint,
    status: uint,
    created-at: uint,
    updated-at: uint,
    description: (string-ascii 256),
    metadata: (string-ascii 512)
  }
)

;; Dispute structure
(define-map disputes
  { dispute-id: uint }
  {
    payment-id: uint,
    initiator: principal,
    status: uint,
    reason: (string-ascii 512),
    evidence: (string-ascii 1024),
    created-at: uint,
    resolved-at: (optional uint),
    resolver: (optional principal),
    resolution-notes: (optional (string-ascii 512))
  }
)

;; Payment to dispute mapping
(define-map payment-disputes
  { payment-id: uint }
  { dispute-id: uint }
)

;; Authorized arbitrators
(define-map arbitrators
  { arbitrator: principal }
  { is-active: bool, reputation: uint }
)

;; Transaction history for timestamp tracking
(define-map transaction-log
  { tx-id: uint }
  { 
    caller: principal,
    action: (string-ascii 64),
    timestamp: uint
  }
)

;; ===== UTILITY FUNCTIONS =====

;; Get current timestamp equivalent
(define-private (get-current-time)
  (begin
    (var-set transaction-counter (+ (var-get transaction-counter) u1))
    (var-get transaction-counter)
  )
)

;; Log transaction
(define-private (log-transaction (action (string-ascii 64)))
  (let 
    (
      (current-time (get-current-time))
    )
    (map-set transaction-log
      { tx-id: current-time }
      {
        caller: tx-sender,
        action: action,
        timestamp: current-time
      }
    )
    current-time
  )
)

;; Check if time period has elapsed
(define-private (is-time-elapsed (start-time uint) (duration uint))
  (>= (- (var-get transaction-counter) start-time) duration)
)

;; ===== PAYMENT FUNCTIONS =====

;; Create a new payment
(define-public (create-payment 
  (payee principal) 
  (amount uint) 
  (description (string-ascii 256))
  (metadata (string-ascii 512)))
  (let 
    (
      (payment-id (var-get next-payment-id))
      (current-time (log-transaction "create-payment"))
    )
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (map-set payments
      { payment-id: payment-id }
      {
        payer: tx-sender,
        payee: payee,
        amount: amount,
        status: status-pending,
        created-at: current-time,
        updated-at: current-time,
        description: description,
        metadata: metadata
      }
    )
    (var-set next-payment-id (+ payment-id u1))
    (print { event: "payment-created", payment-id: payment-id, amount: amount, timestamp: current-time })
    (ok payment-id)
  )
)

;; Complete a payment (release funds to payee)
(define-public (complete-payment (payment-id uint))
  (let 
    (
      (payment (unwrap! (map-get? payments { payment-id: payment-id }) err-not-found))
      (current-time (log-transaction "complete-payment"))
    )
    (asserts! (or (is-eq tx-sender (get payer payment)) 
                  (is-eq tx-sender (get payee payment))) err-unauthorized)
    (asserts! (is-eq (get status payment) status-pending) err-invalid-status)
    
    (try! (as-contract (stx-transfer? (get amount payment) tx-sender (get payee payment))))
    (map-set payments
      { payment-id: payment-id }
      (merge payment { 
        status: status-completed, 
        updated-at: current-time 
      })
    )
    (print { event: "payment-completed", payment-id: payment-id, timestamp: current-time })
    (ok true)
  )
)

;; Cancel a payment (refund to payer)
(define-public (cancel-payment (payment-id uint))
  (let 
    (
      (payment (unwrap! (map-get? payments { payment-id: payment-id }) err-not-found))
      (current-time (log-transaction "cancel-payment"))
    )
    (asserts! (is-eq tx-sender (get payer payment)) err-unauthorized)
    (asserts! (is-eq (get status payment) status-pending) err-invalid-status)
    
    (try! (as-contract (stx-transfer? (get amount payment) tx-sender (get payer payment))))
    (map-set payments
      { payment-id: payment-id }
      (merge payment { 
        status: status-cancelled, 
        updated-at: current-time 
      })
    )
    (print { event: "payment-cancelled", payment-id: payment-id, timestamp: current-time })
    (ok true)
  )
)

;; ===== DISPUTE FUNCTIONS =====

;; Initiate a dispute
(define-public (initiate-dispute 
  (payment-id uint) 
  (reason (string-ascii 512))
  (evidence (string-ascii 1024)))
  (let 
    (
      (payment (unwrap! (map-get? payments { payment-id: payment-id }) err-not-found))
      (dispute-id (var-get next-dispute-id))
      (current-time (log-transaction "initiate-dispute"))
    )
    ;; Check if payment exists and caller is authorized
    (asserts! (or (is-eq tx-sender (get payer payment)) 
                  (is-eq tx-sender (get payee payment))) err-unauthorized)
    
    ;; Check payment status allows disputes
    (asserts! (or (is-eq (get status payment) status-pending)
                  (is-eq (get status payment) status-completed)) err-invalid-status)
    
    ;; Check if dispute already exists for this payment
    (asserts! (is-none (map-get? payment-disputes { payment-id: payment-id })) err-already-exists)
    
    ;; Check if dispute window is still open
    (asserts! (not (is-time-elapsed (get created-at payment) (var-get dispute-timeout))) err-dispute-expired)
    
    ;; Charge dispute fee
    (try! (stx-transfer? (var-get dispute-fee) tx-sender (as-contract tx-sender)))
    
    ;; Create dispute record
    (map-set disputes
      { dispute-id: dispute-id }
      {
        payment-id: payment-id,
        initiator: tx-sender,
        status: dispute-open,
        reason: reason,
        evidence: evidence,
        created-at: current-time,
        resolved-at: none,
        resolver: none,
        resolution-notes: none
      }
    )
    
    ;; Link payment to dispute
    (map-set payment-disputes
      { payment-id: payment-id }
      { dispute-id: dispute-id }
    )
    
    ;; Update payment status
    (map-set payments
      { payment-id: payment-id }
      (merge payment { 
        status: status-disputed, 
        updated-at: current-time 
      })
    )
    
    (var-set next-dispute-id (+ dispute-id u1))
    (print { event: "dispute-initiated", payment-id: payment-id, dispute-id: dispute-id, timestamp: current-time })
    (ok dispute-id)
  )
)

;; Assign arbitrator to dispute
(define-public (assign-arbitrator (dispute-id uint) (arbitrator principal))
  (let 
    (
      (dispute (unwrap! (map-get? disputes { dispute-id: dispute-id }) err-not-found))
      (current-time (log-transaction "assign-arbitrator"))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-eq (get status dispute) dispute-open) err-invalid-dispute-status)
    (asserts! (default-to false (get is-active (map-get? arbitrators { arbitrator: arbitrator }))) err-unauthorized)
    
    (map-set disputes
      { dispute-id: dispute-id }
      (merge dispute { 
        status: dispute-investigating,
        resolver: (some arbitrator)
      })
    )
    (print { event: "arbitrator-assigned", dispute-id: dispute-id, arbitrator: arbitrator, timestamp: current-time })
    (ok true)
  )
)

;; Resolve dispute
(define-public (resolve-dispute 
  (dispute-id uint) 
  (resolution uint) 
  (resolution-notes (string-ascii 512)))
  (let 
    (
      (dispute (unwrap! (map-get? disputes { dispute-id: dispute-id }) err-not-found))
      (payment (unwrap! (map-get? payments { payment-id: (get payment-id dispute) }) err-not-found))
      (current-time (log-transaction "resolve-dispute"))
    )
    (asserts! (is-some (get resolver dispute)) err-unauthorized)
    (asserts! (is-eq tx-sender (unwrap-panic (get resolver dispute))) err-unauthorized)
    (asserts! (is-eq (get status dispute) dispute-investigating) err-invalid-dispute-status)
    (asserts! (<= resolution dispute-dismissed) err-invalid-dispute-status)
    
    ;; Process resolution based on outcome
    (if (is-eq resolution dispute-resolved-favor-payer)
      ;; Refund to payer
      (try! (as-contract (stx-transfer? (get amount payment) tx-sender (get payer payment))))
      ;; Continue with payee receiving funds or keep in escrow
      (if (is-eq resolution dispute-resolved-favor-payee)
        (try! (as-contract (stx-transfer? (get amount payment) tx-sender (get payee payment))))
        true ;; For dismissed disputes, funds stay in escrow
      )
    )
    
    ;; Update dispute
    (map-set disputes
      { dispute-id: dispute-id }
      (merge dispute { 
        status: resolution,
        resolved-at: (some current-time),
        resolution-notes: (some resolution-notes)
      })
    )
    
    ;; Update payment status
    (let ((new-payment-status 
      (if (is-eq resolution dispute-resolved-favor-payer)
        status-refunded
        (if (is-eq resolution dispute-resolved-favor-payee)
          status-completed
          status-disputed ;; Keep disputed for dismissed cases
        )
      )))
      (map-set payments
        { payment-id: (get payment-id dispute) }
        (merge payment { 
          status: new-payment-status, 
          updated-at: current-time 
        })
      )
    )
    
    ;; Refund dispute fee if resolved in favor of initiator
    (if (or (is-eq resolution dispute-resolved-favor-payer)
            (and (is-eq resolution dispute-resolved-favor-payee)
                 (is-eq (get initiator dispute) (get payee payment))))
      (try! (as-contract (stx-transfer? (var-get dispute-fee) tx-sender (get initiator dispute))))
      true
    )
    
    (print { event: "dispute-resolved", dispute-id: dispute-id, resolution: resolution, timestamp: current-time })
    (ok true)
  )
)

;; ===== ARBITRATOR MANAGEMENT =====

;; Add arbitrator
(define-public (add-arbitrator (arbitrator principal))
  (let 
    (
      (current-time (log-transaction "add-arbitrator"))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set arbitrators
      { arbitrator: arbitrator }
      { is-active: true, reputation: u100 }
    )
    (print { event: "arbitrator-added", arbitrator: arbitrator, timestamp: current-time })
    (ok true)
  )
)

;; Remove arbitrator
(define-public (remove-arbitrator (arbitrator principal))
  (let 
    (
      (current-time (log-transaction "remove-arbitrator"))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set arbitrators
      { arbitrator: arbitrator }
      { is-active: false, reputation: u0 }
    )
    (print { event: "arbitrator-removed", arbitrator: arbitrator, timestamp: current-time })
    (ok true)
  )
)

;; ===== ADMINISTRATIVE FUNCTIONS =====

;; Update dispute fee
(define-public (set-dispute-fee (new-fee uint))
  (let 
    (
      (current-time (log-transaction "set-dispute-fee"))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set dispute-fee new-fee)
    (print { event: "dispute-fee-updated", new-fee: new-fee, timestamp: current-time })
    (ok true)
  )
)

;; Update dispute timeout
(define-public (set-dispute-timeout (new-timeout uint))
  (let 
    (
      (current-time (log-transaction "set-dispute-timeout"))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set dispute-timeout new-timeout)
    (print { event: "dispute-timeout-updated", new-timeout: new-timeout, timestamp: current-time })
    (ok true)
  )
)

;; Emergency withdrawal (owner only)
(define-public (emergency-withdraw (amount uint) (recipient principal))
  (let 
    (
      (current-time (log-transaction "emergency-withdraw"))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (try! (as-contract (stx-transfer? amount tx-sender recipient)))
    (print { event: "emergency-withdrawal", amount: amount, recipient: recipient, timestamp: current-time })
    (ok true)
  )
)

;; ===== EVIDENCE AND ESCALATION =====

;; Add evidence to existing dispute
(define-public (add-evidence (dispute-id uint) (additional-evidence (string-ascii 512)))
  (let 
    (
      (dispute (unwrap! (map-get? disputes { dispute-id: dispute-id }) err-not-found))
      (payment (unwrap! (map-get? payments { payment-id: (get payment-id dispute) }) err-not-found))
      (current-time (log-transaction "add-evidence"))
    )
    (asserts! (or (is-eq tx-sender (get payer payment)) 
                  (is-eq tx-sender (get payee payment))) err-unauthorized)
    (asserts! (is-eq (get status dispute) dispute-open) err-invalid-dispute-status)
    
    (map-set disputes
      { dispute-id: dispute-id }
      (merge dispute { 
        evidence: (unwrap-panic (as-max-len? 
          (concat (concat (get evidence dispute) " | ") additional-evidence) u1024))
      })
    )
    (print { event: "evidence-added", dispute-id: dispute-id, timestamp: current-time })
    (ok true)
  )
)

;; Escalate dispute (if initial resolution fails)
(define-public (escalate-dispute (dispute-id uint) (escalation-reason (string-ascii 256)))
  (let 
    (
      (dispute (unwrap! (map-get? disputes { dispute-id: dispute-id }) err-not-found))
      (payment (unwrap! (map-get? payments { payment-id: (get payment-id dispute) }) err-not-found))
      (current-time (log-transaction "escalate-dispute"))
    )
    (asserts! (or (is-eq tx-sender (get payer payment)) 
                  (is-eq tx-sender (get payee payment))) err-unauthorized)
    (asserts! (>= (get status dispute) dispute-resolved-favor-payer) err-invalid-dispute-status)
    
    ;; Reset dispute to open status for re-investigation
    (map-set disputes
      { dispute-id: dispute-id }
      (merge dispute { 
        status: dispute-open,
        resolver: none,
        resolution-notes: (some escalation-reason)
      })
    )
    (print { event: "dispute-escalated", dispute-id: dispute-id, timestamp: current-time })
    (ok true)
  )
)

;; ===== READ-ONLY FUNCTIONS =====

;; Get payment details
(define-read-only (get-payment (payment-id uint))
  (map-get? payments { payment-id: payment-id })
)

;; Get dispute details
(define-read-only (get-dispute (dispute-id uint))
  (map-get? disputes { dispute-id: dispute-id })
)

;; Get dispute for payment
(define-read-only (get-dispute-for-payment (payment-id uint))
  (match (map-get? payment-disputes { payment-id: payment-id })
    dispute-ref (map-get? disputes { dispute-id: (get dispute-id dispute-ref) })
    none
  )
)

;; Check if user can dispute payment
(define-read-only (can-dispute-payment (payment-id uint) (user principal))
  (match (map-get? payments { payment-id: payment-id })
    payment 
      (and 
        (or (is-eq user (get payer payment)) (is-eq user (get payee payment)))
        (or (is-eq (get status payment) status-pending) 
            (is-eq (get status payment) status-completed))
        (is-none (map-get? payment-disputes { payment-id: payment-id }))
        (not (is-time-elapsed (get created-at payment) (var-get dispute-timeout)))
      )
    false
  )
)

;; Get arbitrator info
(define-read-only (get-arbitrator (arbitrator principal))
  (map-get? arbitrators { arbitrator: arbitrator })
)

;; Check if arbitrator is active
(define-read-only (is-active-arbitrator (arbitrator principal))
  (default-to false (get is-active (map-get? arbitrators { arbitrator: arbitrator })))
)

;; Get payment status string
(define-read-only (get-payment-status-string (status uint))
  (if (is-eq status status-pending) "pending"
    (if (is-eq status status-completed) "completed"
      (if (is-eq status status-failed) "failed"
        (if (is-eq status status-cancelled) "cancelled"
          (if (is-eq status status-disputed) "disputed"
            (if (is-eq status status-refunded) "refunded"
              "unknown"
            )
          )
        )
      )
    )
  )
)

;; Get dispute status string
(define-read-only (get-dispute-status-string (status uint))
  (if (is-eq status dispute-open) "open"
    (if (is-eq status dispute-investigating) "investigating"
      (if (is-eq status dispute-resolved-favor-payer) "resolved-favor-payer"
        (if (is-eq status dispute-resolved-favor-payee) "resolved-favor-payee"
          (if (is-eq status dispute-dismissed) "dismissed"
            "unknown"
          )
        )
      )
    )
  )
)

;; Get contract balance
(define-read-only (get-contract-balance)
  (stx-get-balance (as-contract tx-sender))
)

;; Get current dispute fee
(define-read-only (get-dispute-fee)
  (var-get dispute-fee)
)

;; Get dispute timeout
(define-read-only (get-dispute-timeout)
  (var-get dispute-timeout)
)

;; Get current transaction counter (time equivalent)
(define-read-only (get-current-transaction-count)
  (var-get transaction-counter)
)

;; Get transaction log entry
(define-read-only (get-transaction-log (tx-id uint))
  (map-get? transaction-log { tx-id: tx-id })
)

;; ===== UTILITY READ-ONLY FUNCTIONS =====

;; Update payment status (internal use)
(define-private (update-payment-status (payment-id uint) (new-status uint))
  (match (map-get? payments { payment-id: payment-id })
    payment
      (begin
        (map-set payments
          { payment-id: payment-id }
          (merge payment { 
            status: new-status, 
            updated-at: (var-get transaction-counter)
          })
        )
        (ok true)
      )
    err-not-found
  )
)

;; Check if dispute is expired
(define-read-only (is-dispute-expired (payment-id uint))
  (match (map-get? payments { payment-id: payment-id })
    payment
      (is-time-elapsed (get created-at payment) (var-get dispute-timeout))
    true
  )
)

;; Get payment statistics
(define-read-only (get-payment-stats)
  {
    total-payments: (- (var-get next-payment-id) u1),
    total-disputes: (- (var-get next-dispute-id) u1),
    current-time: (var-get transaction-counter),
    contract-balance: (stx-get-balance (as-contract tx-sender))
  }
)

;; Get dispute statistics
(define-read-only (get-dispute-stats)
  {
    total-disputes: (- (var-get next-dispute-id) u1),
    dispute-fee: (var-get dispute-fee),
    dispute-timeout: (var-get dispute-timeout),
    current-time: (var-get transaction-counter)
  }
)

;; Check time difference between two transactions
(define-read-only (get-time-difference (start-time uint) (end-time uint))
  (if (>= end-time start-time)
    (- end-time start-time)
    u0
  )
)

;; ===== BATCH OPERATIONS =====

;; Batch payment status update (admin only)
(define-public (batch-update-status (payment-ids (list 10 uint)) (new-status uint))
  (let 
    (
      (current-time (log-transaction "batch-update-status"))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-status status-refunded) err-invalid-status)
    
    (map update-payment-status-internal payment-ids (list new-status new-status new-status new-status new-status new-status new-status new-status new-status new-status))
    (print { event: "batch-status-updated", count: (len payment-ids), new-status: new-status, timestamp: current-time })
    (ok true)
  )
)

;; Helper for batch operations
(define-private (update-payment-status-internal (payment-id uint) (new-status uint))
  (match (map-get? payments { payment-id: payment-id })
    payment
      (map-set payments
        { payment-id: payment-id }
        (merge payment { 
          status: new-status, 
          updated-at: (var-get transaction-counter)
        })
      )
    false
  )
)

;; ===== INITIALIZATION =====

;; Initialize contract with owner as first arbitrator
(define-private (init)
  (let 
    (
      (init-time (get-current-time))
    )
    (map-set arbitrators
      { arbitrator: contract-owner }
      { is-active: true, reputation: u100 }
    )
    (print { event: "contract-initialized", owner: contract-owner, timestamp: init-time })
    (ok true)
  )
)

;; Call initialization
(init)