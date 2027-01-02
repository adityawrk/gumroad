# frozen_string_literal: true

class AdultKeywordDetector
  # The tokenizer turns every non-letter character into a space, so a keyword written with a
  # hyphen or a slash ("pin-up", "AB/DL") never shows up as one token. These keywords are
  # matched against the raw text instead. The parts must touch the hyphen or slash, so
  # "pin up a notice" does not match.
  PUNCTUATED_ADULT_KEYWORD_REGEX = /\b(pin-up|ab\/dl)\b/i

  ADULT_KEYWORD_REGEX = Regexp.new(
    "\\b(" +
      ["futa", "pussy", "bondage", "bdsm", "lewd", "ahegao", "nude", "milking", "topless", "lolita", "lewds",
       "creampie", "dildo", "gape", "semen", "cuckold", "hairjob", "tickling", "hogtied", "uncensored", "thong",
       "pinup", "impregnation", "gagged", "hentai", "squirt", "orgasm", "virginkiller", "abdl", "crotch",
       "breast inflation", "granblue", "lingerie",
       "boudoir", "kink", "shibari", "gutpunch", "gutpunching", "abs punch", "necro",
       "vibrator", "fetish", "nsfw", "footjob", "joi"].join("|") +
    ")\\b"
  ).freeze

  # From https://stackoverflow.com/a/4052294/3315873
  # There are three cases in Unicode, not two. Furthermore, you also have non-cased letters.
  # Letters in general are specified by the \pL property, and each of these also belongs to exactly one of five
  # subcategories:
  #
  # uppercase letters, specified with \p{Lu}; eg: AÇǱÞΣSSὩΙST
  # titlecase letters, specified with \p{Lt}; eg: ǈǲSsᾨSt (actually Ss and St are an upper- and then a lowercase letter, but they are what you get if you ask for the titlecase of ß and ﬅ, respectively)
  # lowercase letters, specified with \p{Ll}; eg: aαçǳςσþßᾡﬅ
  # modifier letters, specified with \p{Lm}; eg: ʰʲᴴᴭʺˈˠᵠꜞ
  # other letters, specified with \p{Lo}; eg: ƻאᎯᚦ京

  # We use this regex to get "words" from text.
  # Matches
  #   a sequence of one or more letters starting with an uppercase or titlecase letter
  #   OR
  #   a sequence of one more letters made up of only uppercase and/or titlecase letters
  TOKENIZATION_REGEX = /((?:[\p{Lu}\p{Lt}]?[\p{Ll}\p{Lm}\p{Lo}]+)|(?:[\p{Lu}\p{Lt}])+)/

  # We use this regex to change non-letter characters to a space.
  # Matches any unicode letter or a space.
  NOT_LETTER_OR_SPACE_REGEX = /[^\p{Lu}\p{Lt}\p{Ll}\p{Lm}\p{Lo} ]/

  # Pure-regex check kept side-effect-free for read, checkout, PayPal, and indexing paths.
  def self.adult?(text)
    matched_keyword(text).present?
  end

  # Write-time check for user-authored submissions (reviews, comments, product listings)
  # that optionally disambiguates Scunthorpe false positives via AdultKeywordDecisionGate.
  def self.adult_for_submission?(text, context: nil)
    keywords = matched_keywords(text)
    return false if keywords.empty?
    return true unless defined?(Feature) && Feature.active?(ContentModeration::AdultKeywordDecisionGate::FEATURE_FLAG)

    ContentModeration::AdultKeywordDecisionGate.adult?(
      text,
      matched_keywords: keywords,
      context: context,
    )
  end

  # Returns the first adult keyword found in the text, or nil.
  def self.matched_keyword(text)
    matched_keywords(text).first
  end

  # Returns all unique adult keywords matched in the text (tokenized + punctuated).
  def self.matched_keywords(text)
    return [] if text.blank?

    tokens = text.gsub(NOT_LETTER_OR_SPACE_REGEX, " ").scan(TOKENIZATION_REGEX).flatten.map(&:downcase)
    tokens_as_string = tokens.join(" ")

    token_matches = tokens_as_string.scan(ADULT_KEYWORD_REGEX).flatten
    punctuated_matches = text.to_s.scan(PUNCTUATED_ADULT_KEYWORD_REGEX).flatten.map(&:downcase)

    (token_matches + punctuated_matches).uniq
  end
end
