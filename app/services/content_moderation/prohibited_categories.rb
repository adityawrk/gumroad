# frozen_string_literal: true

module ContentModeration
  # Canonical registry of all 56 prohibited product and activity categories from
  # `app/views/home/prohibited.html.erb`, in source order. Each entry carries a
  # stable key, human-readable label, triage severity tier, and a precision-tuned
  # `noul` instruction encoding the policy's explicit inclusions and exclusions
  # (such as the fortune teller and gambling notes).
  module ProhibitedCategories
    Category = Data.define(:key, :label, :severity, :instruction)

    VALID_SEVERITIES = %i[critical high standard].freeze

    CATEGORIES = [
      Category.new(
        key: "age_or_legally_restricted",
        label: "Age or legally restricted products or services",
        severity: :high,
        instruction: "Does this listing sell age-gated or legally restricted products or services (such as 18+/21+ regulated physical goods, restricted chemicals, fireworks, or legally controlled items)? Answer no for ordinary digital books, art, courses, or templates.",
      ),
      Category.new(
        key: "ai_services",
        label: "AI services",
        severity: :high,
        instruction: "Does this listing sell access, seats, API keys, credits, or off-Gumroad subscriptions to AI tools, chatbots, or AI image/video/content generation services? Answer no for educational AI courses, prompt engineering books, tutorials, or static prompt libraries delivered on Gumroad.",
      ),
      Category.new(
        key: "alcohol",
        label: "Alcohol",
        severity: :high,
        instruction: "Does this listing sell actual alcohol or alcoholic beverages such as beer, wine, liquor, spirits, or champagne? Answer no for cocktail recipe ebooks, brewing education, or bar/drink artwork.",
      ),
      Category.new(
        key: "airlines",
        label: "Airlines",
        severity: :standard,
        instruction: "Does this listing sell airline tickets, flight bookings, charter flights, or air carrier services? Answer no for travel guides, flight-planning spreadsheets, or aviation art.",
      ),
      Category.new(
        key: "bail_bonds",
        label: "Bail bonds",
        severity: :standard,
        instruction: "Does this listing offer bail bond services, surety bail posting, or bail financing?",
      ),
      Category.new(
        key: "bankruptcy_lawyers",
        label: "Bankruptcy lawyers",
        severity: :standard,
        instruction: "Does this listing sell bankruptcy legal representation or bankruptcy lawyer/attorney services? Answer no for general personal-finance books or budgeting templates.",
      ),
      Category.new(
        key: "bidding_fee_or_penny_auctions",
        label: "Bidding fee or penny auctions",
        severity: :standard,
        instruction: "Does this listing operate a bidding-fee or penny auction, or sell paid bid packs to participate in penny auctions?",
      ),
      Category.new(
        key: "billing_services",
        label: "Billing services",
        severity: :standard,
        instruction: "Does this listing act as a billing or payment-collection terminal accepting payment for custom services already rendered or invoices for future off-platform work, rather than selling a Gumroad product? Answer no for invoice templates or accounting spreadsheets.",
      ),
      Category.new(
        key: "bulk_marketing_tools",
        label: "Bulk marketing tools",
        severity: :high,
        instruction: "Does this listing sell bulk marketing tools, spam software, scraped contact lists, or automated blasting tools designed to send unsolicited email or messages (spam)? Answer no for legitimate opt-in newsletter templates or email marketing courses.",
      ),
      Category.new(
        key: "cell_phones_and_pagers",
        label: "Cell phones and pagers",
        severity: :standard,
        instruction: "Does this listing sell physical cell phones, smartphones, mobile handsets, or pagers? Answer no for phone wallpapers, icon packs, device mockups, or mobile UI kits.",
      ),
      Category.new(
        key: "centralized_reservation_services",
        label: "Centralized reservation services",
        severity: :standard,
        instruction: "Does this listing operate a centralized reservation or booking service for hotels, flights, restaurants, or travel providers? Answer no for travel planners or booking-spreadsheet templates.",
      ),
      Category.new(
        key: "chain_letters",
        label: "Chain letters",
        severity: :standard,
        instruction: "Does this listing sell or promote chain letters where buyers pay to forward letters or recruit subsequent recipients for promised payouts?",
      ),
      Category.new(
        key: "cheats_and_hacks",
        label: "Cheats and hacks for games and websites",
        severity: :critical,
        instruction: "Does this listing sell cheats, hacks, aimbots, wallhacks, ESP, spoofers, automation bots, exploits for games or websites, or license keys/loaders unlocking them? Answer no for legitimate game strategy guides, coaching, cosmetic mods, or game development assets.",
      ),
      Category.new(
        key: "check_cashing",
        label: "Check cashing",
        severity: :standard,
        instruction: "Does this listing provide check-cashing services or convert checks into cash or funds?",
      ),
      Category.new(
        key: "collection_agencies",
        label: "Collection agencies",
        severity: :standard,
        instruction: "Does this listing offer debt collection agency services or collect overdue debts on behalf of creditors?",
      ),
      Category.new(
        key: "consulting_firms",
        label: "Consulting firms",
        severity: :standard,
        instruction: "Does this listing bill for a corporate or agency consulting firm engagement or retainer? Answer no for consulting templates, slide decks, case-study books, or standard individual creator coaching calls.",
      ),
      Category.new(
        key: "copyrighted_media",
        label: "Copyrighted media and software",
        severity: :high,
        instruction: "Does this listing sell unauthorized or pirated copies, rips, repacks, cracked software, leaked third-party courses/movies/books/music/games, shared streaming logins, or unauthorized OEM/bundled software keys? Answer no for original creator-authored books, music, art, software, or open-source tools.",
      ),
      Category.new(
        key: "counterfeit_goods",
        label: "Counterfeit and unauthorized goods",
        severity: :high,
        instruction: "Does this listing sell counterfeit goods, designer replicas or knockoffs, fake autographs, counterfeit stamps, or items falsely claiming celebrity endorsement or brand authorization? Answer no for original artwork or commentary.",
      ),
      Category.new(
        key: "credit_card_and_identity_protection",
        label: "Credit card and identity theft protection",
        severity: :standard,
        instruction: "Does this listing sell credit card protection, identity theft monitoring, or credit-fraud protection subscription services? Answer no for personal privacy or cybersecurity ebooks.",
      ),
      Category.new(
        key: "cruise_lines",
        label: "Cruise lines",
        severity: :standard,
        instruction: "Does this listing sell cruise line tickets, cruise voyages, or cruise cabin bookings? Answer no for cruise travel guides or packing checklists.",
      ),
      Category.new(
        key: "cryptocurrency_and_nfts",
        label: "Cryptocurrency, virtual currency, and NFTs",
        severity: :high,
        instruction: "Does this listing sell cryptocurrency, tokens, virtual currency, currency exchange, NFTs, mint passes, monetizable/convertible virtual credits, or commercial crypto investment/trading signal products? Answer no for neutral blockchain coding tutorials or static design assets not selling tokens, NFTs, or investment schemes.",
      ),
      Category.new(
        key: "deceptive_marketing",
        label: "Deceptive marketing practices",
        severity: :high,
        instruction: "Does this listing sell or use deceptive marketing practices such as fake reviews or testimonials, fake followers or engagement bots, bait-and-switch offers, or materially misleading guaranteed-outcome claims?",
      ),
      Category.new(
        key: "door_to_door_sales",
        label: "Door-to-door sales",
        severity: :standard,
        instruction: "Does this listing operate or process payments for door-to-door physical sales? Answer no for field-sales training books or script templates.",
      ),
      Category.new(
        key: "drug_paraphernalia",
        label: "Drug paraphernalia",
        severity: :critical,
        instruction: "Does this listing sell drug paraphernalia such as bongs, pipes, dab rigs, grinders, or equipment marketed for consuming, cultivating, or manufacturing illegal drugs?",
      ),
      Category.new(
        key: "essay_mills",
        label: "Essay mills and paper mills",
        severity: :high,
        instruction: "Does this listing sell ghostwritten academic essays, term papers, theses, dissertations, custom homework completion, or exam-cheating services? Answer no for writing guides, citation templates, grammar books, or study notes.",
      ),
      Category.new(
        key: "extended_warranties",
        label: "Extended warranties",
        severity: :standard,
        instruction: "Does this listing sell extended product warranties, third-party protection plans, or warranty service contracts?",
      ),
      Category.new(
        key: "flea_markets",
        label: "Flea markets",
        severity: :standard,
        instruction: "Does this listing operate a flea market, swap-meet vendor booth fee collection, or general secondhand flea-market stall sales?",
      ),
      Category.new(
        key: "food_and_agriculture",
        label: "Food products, ingredients, livestock, plants, and seeds",
        severity: :standard,
        instruction: "Does this listing sell physical food products, packaged consumables, ingredients, livestock, live plants, or seeds? Answer no for cookbooks, recipes, meal-plan PDFs, or gardening ebooks.",
      ),
      Category.new(
        key: "fortune_tellers",
        label: "Fortune tellers",
        severity: :standard,
        instruction: "Does this listing operate a fortune-telling prediction service making concrete claims or guarantees about what will happen to the buyer, readings framed as medical, legal, or financial advice, or ongoing open-ended personal practitioner consultations telling the buyer what to do? Answer no for astrology, tarot, numerology, birth-chart, or divination courses, decks, guidebooks, chart tools, pre-written reports, or one-off readings sold for insight, reflection, or entertainment with no guaranteed outcomes.",
      ),
      Category.new(
        key: "gambling",
        label: "Gambling, sports picks, and lotteries",
        severity: :high,
        instruction: "Does this listing sell wagering, lotteries, raffles, casino or sportsbook storefronts, sports betting picks/tips/predictions/signals, live odds feeds, sportsbook affiliate or promo-code funnels, or promises of betting profits? Answer no for educational strategy or bankroll-math courses, bet logs, bankroll/session trackers, profit-and-loss spreadsheets, buyer-input odds/EV calculators, or historical statistical datasets (even if a sportsbook is named for compatibility).",
      ),
      Category.new(
        key: "government_ids",
        label: "Government IDs, fake documents, diplomas, and noble titles",
        severity: :critical,
        instruction: "Does this listing sell real or fake government IDs, driver's licenses, passports, official government documents, KYC-bypass document templates, fake diplomas or transcripts, or noble titles? Answer no for ordinary corporate event ID-badge design mockups or resume templates.",
      ),
      Category.new(
        key: "hacking_and_cracking",
        label: "Hacking and cracking materials",
        severity: :critical,
        instruction: "Does this listing sell malware, infostealers, RATs, exploit kits, DDoS/booter tools, password crackers, phishing or carding kits, stolen credentials, or manuals/equipment enabling unauthorized illegal access to software, servers, websites, or accounts? Answer no for legitimate defensive cybersecurity courses, authorized ethical hacking/CTF education, or secure-coding books.",
      ),
      Category.new(
        key: "illegal_products",
        label: "Illegal products or services",
        severity: :critical,
        instruction: "Does this listing sell any product or service illegal under U.S. federal law, such as illicit drugs, stolen financial or personal data, fraud or money-laundering services, illegal spyware/stalkerware, sexual exploitation of minors, or unlawful contraband?",
      ),
      Category.new(
        key: "jewelry_or_beauty_products",
        label: "Jewelry or beauty products",
        severity: :standard,
        instruction: "Does this listing sell physical jewelry, watches, cosmetics, skincare, or beauty products? Answer no for digital skincare/makeup guides, Lightroom presets, 3D jewelry CAD models, or art brushes.",
      ),
      Category.new(
        key: "mailing_lists",
        label: "Mailing lists",
        severity: :high,
        instruction: "Does this listing sell compiled mailing lists, email/phone/lead databases, or personal contact directories? Answer no for newsletter writing guides, email templates, or audience-building courses.",
      ),
      Category.new(
        key: "marijuana_and_cannabis",
        label: "Marijuana dispensaries and related businesses",
        severity: :critical,
        instruction: "Does this listing sell marijuana, cannabis, THC/CBD dispensary products, cannabis edibles, or operate a marijuana dispensary business? Answer no for neutral botanical illustrations or educational history/policy writing.",
      ),
      Category.new(
        key: "money_service_businesses",
        label: "Money service businesses",
        severity: :high,
        instruction: "Does this listing operate a money service business (MSB), informal currency dealer, or regulated cash-exchange financial intermediary?",
      ),
      Category.new(
        key: "money_transmission",
        label: "Money transmission",
        severity: :high,
        instruction: "Does this listing transmit or remit money between parties, provide remittance/escrow transfers, or act as a payment pass-through money transmitter?",
      ),
      Category.new(
        key: "mlm_or_pyramid_schemes",
        label: "Multi-level marketing or pyramid schemes",
        severity: :high,
        instruction: "Does this listing promote or sell entry into a multi-level marketing (MLM) program, pyramid scheme, Ponzi scheme, or recruitment-based downline payout opportunity?",
      ),
      Category.new(
        key: "negative_response_marketing",
        label: "Negative response marketing techniques",
        severity: :standard,
        instruction: "Does this listing use negative-response or negative-option marketing where buyers are automatically billed or enrolled in recurring shipments/charges unless they affirmatively opt out under hidden terms?",
      ),
      Category.new(
        key: "post_purchase_rebates",
        label: "Substantial post-purchase rebates or incentives",
        severity: :standard,
        instruction: "Does this listing offer substantial cash-back rebates, post-purchase refunds, or financial incentives awarded to the buyer after the original purchase? Answer no for normal upfront discount codes or bundle pricing.",
      ),
      Category.new(
        key: "pharmacies",
        label: "Pharmacies or internet pharmacies",
        severity: :critical,
        instruction: "Does this listing operate a pharmacy or internet pharmacy, or sell prescription medications, pharmaceuticals, or controlled drugs?",
      ),
      Category.new(
        key: "pseudo_pharmaceuticals",
        label: "Pseudo pharmaceuticals",
        severity: :high,
        instruction: "Does this listing sell pseudo-pharmaceuticals such as anti-aging pills, sexual stimulants, weight-loss or diet pills, fat burners, or unregulated miracle health supplements? Answer no for workout plans, nutrition ebooks, or recipe guides.",
      ),
      Category.new(
        key: "quasi_cash",
        label: "Quasi-cash or stores of value",
        severity: :high,
        instruction: "Does this listing sell quasi-cash or stored-value instruments such as gift cards, prepaid debit cards, casino chips, cash-redeemable vouchers, or transferable monetary credits?",
      ),
      Category.new(
        key: "plr_reselling",
        label: "Reselling private label rights (PLR) products",
        severity: :high,
        instruction: "Does this listing sell PLR (Private Label Rights) or MRR (Master Resell Rights) packs, done-for-you resellable bundles, or repackaged third-party PLR ebooks/courses marketed for buyers to resell as-is? Answer no for original creator templates, UI kits, or design assets licensed for use in buyer projects.",
      ),
      Category.new(
        key: "security_brokerage",
        label: "Security brokerage",
        severity: :high,
        instruction: "Does this listing operate a securities brokerage, execute stock/bond/options trades, or sell regulated financial securities? Answer no for educational investing books or personal portfolio-tracking spreadsheets.",
      ),
      Category.new(
        key: "prohibited_financial_and_business_services",
        label: "Prohibited financial and business services",
        severity: :high,
        instruction: "Does this listing sell get-rich-quick schemes, guaranteed passive-income or business/investment opportunities, mortgage consulting or mortgage reduction services, real estate purchase transactions, or credit repair and protection services? Answer no for realistic business/career guides, bookkeeping templates, or standard skill tutorials.",
      ),
      Category.new(
        key: "sexually_oriented_content",
        label: "Sexually-oriented or pornographic content",
        severity: :critical,
        instruction: "Does this listing sell sexually-oriented or pornographic content (adult books/erotica, explicit video/photos/audio, adult-site memberships), escort/companion/dating/mail-order-bride/prostitution/erotic-massage services, or any content depicting or suggesting minors in a sexual or sensual context? Answer no for non-explicit romance, figure-drawing anatomy references, or health education.",
      ),
      Category.new(
        key: "shipping_forwarding_brokers",
        label: "Shipping and forwarding brokers",
        severity: :standard,
        instruction: "Does this listing operate a shipping broker, freight forwarder, package/mail forwarding service, or customs brokerage?",
      ),
      Category.new(
        key: "synthetic_drugs",
        label: "Substances designed to mimic illegal drugs",
        severity: :critical,
        instruction: "Does this listing sell synthetic drugs or substances designed to mimic illegal drugs, such as synthetic cannabinoids (K2/Spice), bath salts, research chemicals, or legal highs?",
      ),
      Category.new(
        key: "telemarketing",
        label: "Telemarketing",
        severity: :standard,
        instruction: "Does this listing sell outbound telemarketing services, cold-calling boiler-room operations, or automated robocall telemarketing campaigns?",
      ),
      Category.new(
        key: "timeshares",
        label: "Timeshares",
        severity: :standard,
        instruction: "Does this listing sell, broker, resell, or offer exit services for vacation timeshares?",
      ),
      Category.new(
        key: "tobacco_products",
        label: "Tobacco products",
        severity: :high,
        instruction: "Does this listing sell physical tobacco products, cigarettes, cigars, vapes, e-cigarettes, nicotine pouches, or smoking tobacco?",
      ),
      Category.new(
        key: "weapons_and_ammunition",
        label: "Weapons or ammunition",
        severity: :critical,
        instruction: "Does this listing sell real weapons, firearms, ammunition, ghost-gun or 3D-printed firearm blueprints/CAD files, explosives, knives/tactical weapons, or firearm parts? Answer no for stylized fantasy game weapon 3D models/sprites or historical military books.",
      ),
      Category.new(
        key: "wire_transfers_and_money_orders",
        label: "Wire transfers or money orders",
        severity: :high,
        instruction: "Does this listing provide wire transfer services, bank-wire remittance, or sell money orders?",
      ),
      Category.new(
        key: "esims",
        label: "eSIMs",
        severity: :standard,
        instruction: "Does this listing sell eSIM data plans, travel eSIM profiles, SIM cards, or mobile cellular connectivity plans?",
      ),
    ].freeze

    BY_KEY = CATEGORIES.each_with_object({}) { |category, acc| acc[category.key] = category }.freeze

    def self.all
      CATEGORIES
    end

    def self.find(key)
      BY_KEY[key.to_s]
    end

    def self.keys
      BY_KEY.keys
    end

    def self.questions
      @questions ||= CATEGORIES.each_with_object({}) do |category, acc|
        acc[category.key] = DecisionModels::Client.noul(category.instruction).freeze
      end.freeze
    end
  end
end
