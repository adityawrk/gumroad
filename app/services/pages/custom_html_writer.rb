# frozen_string_literal: true

require "digest"

# Writes a seller-authored custom HTML page onto anything that has one — a user (their profile
# storefront) or a product (its landing page). Both surfaces store the page the same way (a Page
# record reached through `custom_html` / `custom_html=`), and both need the same care when it is
# written: serialize concurrent writers with a row lock, sanitize the WHOLE resulting document, and
# treat a page that ends up blank as "unpublish the page".
#
# It lives here rather than in a controller because the profile endpoints
# (Api::V2::UsersController) and the product endpoints (Api::V2::LinksController) would otherwise
# each carry their own copy of that logic, and a drift between the two — say, one of them forgetting
# the lock, or sanitizing only the inserted snippet instead of the spliced document — would be a
# correctness or security bug rather than a cosmetic difference.
#
# One caller intentionally does NOT use this service: the general product update
# (Api::V2::LinksController#update) accepts custom_html alongside every other product field and has
# to apply them all inside one transaction with one row lock, so its full-replace logic stays
# inline there. If you change how a page write works, change it in both places.
#
# Both entry points return a Result. `error` is a message meant for the caller (an API client or the
# agent) explaining why nothing was written; when it is nil the write succeeded and
# `previous_custom_html` holds what the page looked like before, so the caller can show a diff or
# offer an undo.
class Pages::CustomHtmlWriter
  Result = Struct.new(:custom_html, :previous_custom_html, :sanitization_report, :error, keyword_init: true) do
    def success? = error.nil?
  end

  PreModeration = Struct.new(:digest, :result, keyword_init: true)
  private_constant :PreModeration

  # Replace the ENTIRE page with `custom_html`. Blank (or HTML that sanitizes down to nothing)
  # unpublishes the page, which is a valid outcome rather than an error.
  def self.replace!(pageable, custom_html)
    previous_custom_html = nil

    if custom_html.blank?
      sanitized_html = nil
      sanitization_report = Ai::PageSanitizer.empty_report
    else
      result = Ai::PageSanitizer.sanitize_with_report(custom_html)
      sanitized_html = result.html.presence
      sanitization_report = result.report
    end

    # Speculatively moderate outside `with_lock` using `moderation_preview: true`
    # so external AI calls never hold a row lock on `users`/`links` and stale
    # snapshots never enqueue false admin notes.
    pre_lock_page = fetch_primary_root_page(pageable)
    pre_lock_previous_html = pre_lock_page&.custom_html
    pre_moderation = pre_moderate_custom_html(pageable, sanitized_html, live_page: pre_lock_page)

    pageable.with_lock do
      # with_lock reloads the row inside the transaction, which swaps in a fresh association cache —
      # so the previous_custom_html read below reflects a concurrent writer's committed page rather
      # than a stale in-memory copy, and the build_page call inside `custom_html=` can't race the
      # pages unique index.
      previous_custom_html = pageable.custom_html
      pageable.custom_html = sanitized_html
      page = pageable.page

      locked_unchanged = pre_moderation && page && previous_custom_html == pre_lock_previous_html
      if locked_unchanged && !pre_moderation.result.passed
        ContentModeration::ModerateRecordService.flush_deferred_comments(page, :page, pre_moderation.result)
        raise_pre_moderation_invalid!(page, pre_moderation.result)
      end

      reuse_pre_moderation = locked_unchanged && pre_moderation.digest.present?
      page.pre_moderated_html_digest = pre_moderation.digest if reuse_pre_moderation

      begin
        pageable.save!
      ensure
        page&.pre_moderated_html_digest = nil
      end

      ContentModeration::ModerateRecordService.flush_deferred_comments(page, :page, pre_moderation.result) if reuse_pre_moderation
    end

    Result.new(custom_html: pageable.custom_html, previous_custom_html:, sanitization_report:)
  end

  # Replace exactly one occurrence of `find` with `replace` inside the existing page, leaving the
  # rest untouched. This is what lets an agent make a small change (a color, a button label) without
  # regenerating the whole page — before it existed, the only write surface was a full replacement,
  # so a seller asking for a tiny tweak could lose their entire hand-built page to a fresh, much
  # smaller regeneration.
  #
  # Passing either checksum makes the edit "guarded": a caller-built undo of an earlier targeted
  # edit. Guarded edits go through check_guarded_edit below.
  def self.edit!(pageable, find:, replace:, expected_custom_html_sha256: nil, result_custom_html_sha256: nil)
    previous_custom_html = nil
    sanitization_report = nil
    edit_error = nil
    guarded = !expected_custom_html_sha256.nil? || !result_custom_html_sha256.nil?

    # Speculatively compute and moderate outside `with_lock` with `moderation_preview: true`.
    # Pre-lock failures are deferred until inside `with_lock` so guarded undos still return
    # PAGE_CHANGED_ERROR when a concurrent edit landed, and stale snapshots never write admin notes.
    pre_lock_page = fetch_primary_root_page(pageable)
    pre_lock_previous_html = pre_lock_page&.custom_html
    candidate_edit = nil
    pre_moderation = nil

    if pre_lock_previous_html.present?
      candidate_edit = compute_edit(
        pre_lock_previous_html,
        find:,
        replace:,
        guarded:,
        expected_custom_html_sha256:,
        result_custom_html_sha256:,
      )
      if candidate_edit.error.nil? && candidate_edit.custom_html.present?
        pre_moderation = pre_moderate_custom_html(pageable, candidate_edit.custom_html, live_page: pre_lock_page)
      end
    end

    pageable.with_lock(requires_new: guarded) do
      previous_custom_html = pageable.custom_html

      if previous_custom_html.blank?
        edit_error = "There is no custom HTML page to edit. Publish one first with the full custom_html update."
        raise ActiveRecord::Rollback
      end

      locked_unchanged = candidate_edit && candidate_edit.error.nil? && previous_custom_html == pre_lock_previous_html
      edit =
        if locked_unchanged
          candidate_edit
        else
          compute_edit(
            previous_custom_html,
            find:,
            replace:,
            guarded:,
            expected_custom_html_sha256:,
            result_custom_html_sha256:,
          )
        end

      if edit.error
        edit_error = edit.error
        raise ActiveRecord::Rollback
      end

      pageable.custom_html = edit.custom_html
      sanitization_report = edit.sanitization_report
      page = pageable.page

      if locked_unchanged && pre_moderation && page && !pre_moderation.result.passed
        ContentModeration::ModerateRecordService.flush_deferred_comments(page, :page, pre_moderation.result)
        raise_pre_moderation_invalid!(page, pre_moderation.result)
      end

      reuse_pre_moderation = locked_unchanged && pre_moderation&.digest.present? && page
      page.pre_moderated_html_digest = pre_moderation.digest if reuse_pre_moderation

      begin
        pageable.save!
      ensure
        page&.pre_moderated_html_digest = nil
      end

      # check_guarded_edit already verified this digest before the save; Page's own before_validation
      # re-sanitizes on save, so this only fires if that ever stops being idempotent.
      if guarded && Digest::SHA256.hexdigest(pageable.custom_html.to_s) != result_custom_html_sha256
        edit_error = RESULT_MISMATCH_ERROR
        raise ActiveRecord::Rollback
      end

      ContentModeration::ModerateRecordService.flush_deferred_comments(page, :page, pre_moderation.result) if reuse_pre_moderation
    end

    return Result.new(error: edit_error) if edit_error

    Result.new(custom_html: pageable.custom_html, previous_custom_html:, sanitization_report:)
  end

  GuardedEdit = Struct.new(:custom_html, :sanitization_report, :error, keyword_init: true)
  SHA256_HEX_FORMAT = /\A[0-9a-f]{64}\z/
  FIND_MISSING_ERROR = "find does not appear in the current custom HTML. Re-read the page and copy the snippet exactly, including whitespace."
  LENGTH_ERROR = "The edited custom_html would be too long (maximum is #{Page::MAX_CUSTOM_HTML_LENGTH} characters)."
  INVALID_CHECKSUMS_ERROR = "Both custom HTML checksums must be valid SHA-256 digests."
  PAGE_CHANGED_ERROR = "The page changed since this undo was prepared. Ask the agent to check it again."
  RESULT_MISMATCH_ERROR = "The original page cannot be restored exactly. No change was saved."

  def self.find_ambiguous_error(occurrences)
    "find matches #{occurrences} places in the current custom HTML. Include more surrounding context so it matches exactly once."
  end

  # Non-mutating validation of a checksum-bound edit, shared with the proposal preview so a guarded
  # undo that previews can't fail at confirm time. `find` must match literally here — the whitespace
  # fallback could splice a different byte sequence than result_custom_html_sha256 was computed from.
  def self.check_guarded_edit(current_custom_html, find:, replace:, expected_custom_html_sha256:, result_custom_html_sha256:)
    unless [expected_custom_html_sha256, result_custom_html_sha256].all? { |digest| digest.is_a?(String) && digest.match?(SHA256_HEX_FORMAT) }
      return GuardedEdit.new(error: INVALID_CHECKSUMS_ERROR)
    end
    return GuardedEdit.new(error: PAGE_CHANGED_ERROR) if Digest::SHA256.hexdigest(current_custom_html.to_s) != expected_custom_html_sha256

    # Lookahead so overlapping begins count too: `scan` consumes each match, reading "aa" in "aaa" as
    # one occurrence when `sub` would splice the leftmost of two.
    occurrences = find.is_a?(String) && find.present? ? current_custom_html.scan(/(?=#{Regexp.escape(find)})/).size : 0
    return GuardedEdit.new(error: FIND_MISSING_ERROR) if occurrences.zero?
    return GuardedEdit.new(error: find_ambiguous_error(occurrences)) if occurrences > 1

    edited = current_custom_html.sub(find) { replace.to_s }
    return GuardedEdit.new(error: LENGTH_ERROR) if edited.length > Page::MAX_CUSTOM_HTML_LENGTH

    result = Ai::PageSanitizer.sanitize_with_report(edited)
    custom_html = result.html.presence
    # Page sanitizes again on save; an exact undo cannot restore a non-fixed-point document.
    return GuardedEdit.new(error: RESULT_MISMATCH_ERROR) if Ai::PageSanitizer.sanitize(custom_html).presence != custom_html
    return GuardedEdit.new(error: RESULT_MISMATCH_ERROR) if Digest::SHA256.hexdigest(custom_html.to_s) != result_custom_html_sha256

    GuardedEdit.new(custom_html:, sanitization_report: result.report)
  end

  def self.compute_edit(current_custom_html, find:, replace:, guarded:, expected_custom_html_sha256:, result_custom_html_sha256:)
    if guarded
      return check_guarded_edit(
        current_custom_html,
        find:,
        replace:,
        expected_custom_html_sha256:,
        result_custom_html_sha256:,
      )
    end

    # `find` must locate exactly one place in the page so the edit is unambiguous. Matching is
    # whitespace-tolerant (Ai::CustomHtmlSnippetMatcher) because agents echo a snippet back with
    # normalized spaces, and an exact-only match would make such an edit permanently unappliable
    # (gumroad-private#1251).
    match = Ai::CustomHtmlSnippetMatcher.match(current_custom_html, find)
    return GuardedEdit.new(error: FIND_MISSING_ERROR) if match.occurrences.zero?
    return GuardedEdit.new(error: find_ambiguous_error(match.occurrences)) if match.occurrences > 1

    # Block form so the replacement is inserted literally — the two-argument form of String#sub
    # treats backslash sequences (\0, \1, \\) in the replacement specially, which would corrupt
    # HTML that legitimately contains backslashes.
    edited = current_custom_html.sub(match.matcher) { replace }
    return GuardedEdit.new(error: LENGTH_ERROR) if edited.length > Page::MAX_CUSTOM_HTML_LENGTH

    # Re-sanitize the whole spliced result, not just the inserted snippet: the replacement can
    # change how surrounding markup parses, so only the full document is safe to check. Blank to
    # nil matches replace!'s normalization, so an edit that empties the page unpublishes it too.
    result = Ai::PageSanitizer.sanitize_with_report(edited)
    GuardedEdit.new(custom_html: result.html.presence, sanitization_report: result.report)
  end
  private_class_method :compute_edit

  # Reads from primary to avoid replica lag and stale `pageable.page` caches.
  def self.fetch_primary_root_page(pageable)
    if defined?(ApplicationRecord) && ApplicationRecord.respond_to?(:connected_to) &&
       defined?(Page) && Page.respond_to?(:roots) && pageable.respond_to?(:id) && pageable.id.present?
      page = ApplicationRecord.connected_to(role: :writing) do
        Page.roots.find_by(pageable_type: pageable.class.base_class.name, pageable_id: pageable.id)
      end
      if page
        if page.respond_to?(:association)
          page.association(:pageable).target = pageable
        else
          page.pageable = pageable
        end
      end
      page
    else
      pageable.page
    end
  end
  private_class_method :fetch_primary_root_page

  def self.pre_moderate_custom_html(pageable, sanitized_html, live_page:)
    return nil if sanitized_html.blank?
    return nil if sanitized_html.length > Page::MAX_CUSTOM_HTML_LENGTH
    return nil if live_page && live_page.custom_html == sanitized_html

    original_html = live_page&.custom_html
    original_preview = live_page&.moderation_preview
    candidate = live_page || Page.new(pageable:, custom_html: sanitized_html, moderation_preview: true)
    return nil if candidate.seller&.vip_creator?

    mutated_live_page = false
    if live_page
      live_page.custom_html = sanitized_html
      live_page.moderation_preview = true
      mutated_live_page = true
    end

    # Skip speculative AI calls when cheap local card-field validation already rejects the HTML.
    if defined?(Nokogiri::HTML5) && candidate.respond_to?(:reject_card_collection_fields, true)
      candidate.errors.clear if candidate.errors.respond_to?(:clear)
      candidate.send(:reject_card_collection_fields)
      return nil if candidate.errors.present?
    end

    check_result = ContentModeration::ModerateRecordService.check(candidate, :page)
    digest = check_result.passed ? Digest::SHA256.hexdigest(sanitized_html) : nil
    PreModeration.new(digest:, result: check_result)
  ensure
    if mutated_live_page
      restore_only_custom_html!(live_page, original_html)
      live_page.moderation_preview = original_preview
      live_page.errors.clear if live_page.errors.respond_to?(:clear)
    end
  end
  private_class_method :pre_moderate_custom_html

  def self.restore_only_custom_html!(page, original_html)
    if page.respond_to?(:restore_attributes) && page.method(:restore_attributes).arity != 0
      page.restore_attributes([:custom_html])
    else
      page.custom_html = original_html
    end
  end
  private_class_method :restore_only_custom_html!

  def self.raise_pre_moderation_invalid!(page, check_result)
    page.errors.clear if page.errors.respond_to?(:clear)
    page.errors.add(
      :base,
      ContentModeration::ModerateRecordService.seller_message(
        check_result.reasons, "page", title: page.title, empty_storefront: check_result.empty_storefront
      ),
    )
    raise ActiveRecord::RecordInvalid, page
  end
  private_class_method :raise_pre_moderation_invalid!
end
