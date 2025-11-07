;; title: satellite-data-exchange
;; version: 1.0.0
;; summary: Satellite imagery marketplace for trading Earth observation data
;; description: Lists available imagery by coordinates and time, manages licensing terms and pricing,
;;              handles automated delivery upon payment, and tracks usage rights and restrictions

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-insufficient-payment (err u104))
(define-constant err-invalid-coordinates (err u105))
(define-constant err-invalid-price (err u106))
(define-constant err-already-purchased (err u107))
(define-constant err-listing-inactive (err u108))
(define-constant err-delivery-not-confirmed (err u109))

;; Data Variables
(define-data-var listing-nonce uint u0)
(define-data-var purchase-nonce uint u0)
(define-data-var platform-fee-percentage uint u2) ;; 2% platform fee

;; Data Maps

;; Store imagery listings with metadata
(define-map imagery-listings
  { listing-id: uint }
  {
    provider: principal,
    latitude: int,
    longitude: int,
    capture-timestamp: uint,
    resolution-meters: uint,
    price-ustx: uint,
    data-hash: (string-ascii 64),
    license-type: (string-ascii 50),
    usage-restrictions: (string-ascii 200),
    active: bool,
    created-at: uint
  }
)

;; Track purchases and access rights
(define-map purchases
  { purchase-id: uint }
  {
    listing-id: uint,
    buyer: principal,
    price-paid: uint,
    purchased-at: uint,
    delivery-confirmed: bool,
    delivery-hash: (optional (string-ascii 64))
  }
)

;; Map buyers to their purchased listings for quick lookup
(define-map buyer-purchases
  { buyer: principal, listing-id: uint }
  { purchase-id: uint, has-access: bool }
)

;; Track provider statistics
(define-map provider-stats
  { provider: principal }
  {
    total-listings: uint,
    total-sales: uint,
    total-revenue: uint
  }
)

;; Track buyer statistics
(define-map buyer-stats
  { buyer: principal }
  {
    total-purchases: uint,
    total-spent: uint
  }
)

;; Public Functions

;; Create a new imagery listing
(define-public (create-listing
    (latitude int)
    (longitude int)
    (capture-timestamp uint)
    (resolution-meters uint)
    (price-ustx uint)
    (data-hash (string-ascii 64))
    (license-type (string-ascii 50))
    (usage-restrictions (string-ascii 200))
  )
  (let
    (
      (listing-id (+ (var-get listing-nonce) u1))
      (provider tx-sender)
    )
    ;; Validate inputs
    (asserts! (and (>= latitude (- 90000000)) (<= latitude 90000000)) err-invalid-coordinates)
    (asserts! (and (>= longitude (- 180000000)) (<= longitude 180000000)) err-invalid-coordinates)
    (asserts! (> price-ustx u0) err-invalid-price)
    
    ;; Create listing
    (map-set imagery-listings
      { listing-id: listing-id }
      {
        provider: provider,
        latitude: latitude,
        longitude: longitude,
        capture-timestamp: capture-timestamp,
        resolution-meters: resolution-meters,
        price-ustx: price-ustx,
        data-hash: data-hash,
        license-type: license-type,
        usage-restrictions: usage-restrictions,
        active: true,
        created-at: stacks-block-height
      }
    )
    
    ;; Update provider stats
    (update-provider-listing-stats provider)
    
    ;; Increment nonce
    (var-set listing-nonce listing-id)
    
    (ok listing-id)
  )
)

;; Purchase imagery listing
(define-public (purchase-listing (listing-id uint))
  (let
    (
      (listing (unwrap! (map-get? imagery-listings { listing-id: listing-id }) err-not-found))
      (buyer tx-sender)
      (price (get price-ustx listing))
      (provider (get provider listing))
      (platform-fee (/ (* price (var-get platform-fee-percentage)) u100))
      (provider-payment (- price platform-fee))
      (purchase-id (+ (var-get purchase-nonce) u1))
    )
    ;; Validate listing is active
    (asserts! (get active listing) err-listing-inactive)
    
    ;; Check if already purchased by this buyer
    (asserts! (is-none (map-get? buyer-purchases { buyer: buyer, listing-id: listing-id })) err-already-purchased)
    
    ;; Transfer payment to provider
    (try! (stx-transfer? provider-payment buyer provider))
    
    ;; Transfer platform fee to contract owner
    (try! (stx-transfer? platform-fee buyer contract-owner))
    
    ;; Record purchase
    (map-set purchases
      { purchase-id: purchase-id }
      {
        listing-id: listing-id,
        buyer: buyer,
        price-paid: price,
        purchased-at: stacks-block-height,
        delivery-confirmed: false,
        delivery-hash: none
      }
    )
    
    ;; Grant access to buyer
    (map-set buyer-purchases
      { buyer: buyer, listing-id: listing-id }
      { purchase-id: purchase-id, has-access: true }
    )
    
    ;; Update statistics
    (update-provider-sales-stats provider price)
    (update-buyer-stats buyer price)
    
    ;; Increment purchase nonce
    (var-set purchase-nonce purchase-id)
    
    (ok purchase-id)
  )
)

;; Confirm delivery of imagery data
(define-public (confirm-delivery (purchase-id uint) (delivery-hash (string-ascii 64)))
  (let
    (
      (purchase (unwrap! (map-get? purchases { purchase-id: purchase-id }) err-not-found))
      (listing-id (get listing-id purchase))
      (listing (unwrap! (map-get? imagery-listings { listing-id: listing-id }) err-not-found))
    )
    ;; Only provider can confirm delivery
    (asserts! (is-eq tx-sender (get provider listing)) err-unauthorized)
    
    ;; Update purchase with delivery confirmation
    (map-set purchases
      { purchase-id: purchase-id }
      (merge purchase {
        delivery-confirmed: true,
        delivery-hash: (some delivery-hash)
      })
    )
    
    (ok true)
  )
)

;; Deactivate a listing
(define-public (deactivate-listing (listing-id uint))
  (let
    (
      (listing (unwrap! (map-get? imagery-listings { listing-id: listing-id }) err-not-found))
    )
    ;; Only provider can deactivate
    (asserts! (is-eq tx-sender (get provider listing)) err-unauthorized)
    
    ;; Update listing status
    (map-set imagery-listings
      { listing-id: listing-id }
      (merge listing { active: false })
    )
    
    (ok true)
  )
)

;; Update platform fee (owner only)
(define-public (update-platform-fee (new-fee-percentage uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee-percentage u10) err-invalid-price) ;; Max 10% fee
    (var-set platform-fee-percentage new-fee-percentage)
    (ok true)
  )
)

;; Read-only Functions

;; Get listing details
(define-read-only (get-listing (listing-id uint))
  (map-get? imagery-listings { listing-id: listing-id })
)

;; Get purchase details
(define-read-only (get-purchase (purchase-id uint))
  (map-get? purchases { purchase-id: purchase-id })
)

;; Check if buyer has access to listing
(define-read-only (has-access (buyer principal) (listing-id uint))
  (match (map-get? buyer-purchases { buyer: buyer, listing-id: listing-id })
    access-record (ok (get has-access access-record))
    (ok false)
  )
)

;; Get provider statistics
(define-read-only (get-provider-stats (provider principal))
  (default-to
    { total-listings: u0, total-sales: u0, total-revenue: u0 }
    (map-get? provider-stats { provider: provider })
  )
)

;; Get buyer statistics
(define-read-only (get-buyer-stats (buyer principal))
  (default-to
    { total-purchases: u0, total-spent: u0 }
    (map-get? buyer-stats { buyer: buyer })
  )
)

;; Get current platform fee percentage
(define-read-only (get-platform-fee)
  (ok (var-get platform-fee-percentage))
)

;; Get total number of listings
(define-read-only (get-listing-count)
  (ok (var-get listing-nonce))
)

;; Get total number of purchases
(define-read-only (get-purchase-count)
  (ok (var-get purchase-nonce))
)

;; Private Functions

;; Update provider listing statistics
(define-private (update-provider-listing-stats (provider principal))
  (let
    (
      (current-stats (get-provider-stats provider))
    )
    (map-set provider-stats
      { provider: provider }
      (merge current-stats {
        total-listings: (+ (get total-listings current-stats) u1)
      })
    )
  )
)

;; Update provider sales statistics
(define-private (update-provider-sales-stats (provider principal) (revenue uint))
  (let
    (
      (current-stats (get-provider-stats provider))
    )
    (map-set provider-stats
      { provider: provider }
      (merge current-stats {
        total-sales: (+ (get total-sales current-stats) u1),
        total-revenue: (+ (get total-revenue current-stats) revenue)
      })
    )
  )
)

;; Update buyer statistics
(define-private (update-buyer-stats (buyer principal) (amount uint))
  (let
    (
      (current-stats (get-buyer-stats buyer))
    )
    (map-set buyer-stats
      { buyer: buyer }
      (merge current-stats {
        total-purchases: (+ (get total-purchases current-stats) u1),
        total-spent: (+ (get total-spent current-stats) amount)
      })
    )
  )
)

