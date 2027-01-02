# frozen_string_literal: true

require "spec_helper"

describe Pages::CustomHtmlWriter do
  describe ".edit! with checksums (the server-built HTML undo)" do
    let(:user) { create(:user) }
    let(:original) { "<section><p>Keep this instruction.</p><footer>Unchanged</footer></section>" }
    let(:find) { "<p><strong>Keep this instruction.</strong></p>" }
    let(:replace) { "<p>Keep this instruction.</p>" }
    let(:current_page) { user.reload.custom_html }
    let(:expected_digest) { Digest::SHA256.hexdigest(current_page) }
    let(:result_digest) { Digest::SHA256.hexdigest(Ai::PageSanitizer.sanitize_with_report(current_page.sub(find) { replace }).html.to_s) }

    before do
      Feature.activate_user(:custom_html_pages, user)
      user.update!(custom_html: "<section><p><strong>Keep this instruction.</strong></p><footer>Unchanged</footer></section>")
    end

    def guarded_edit(**overrides)
      described_class.edit!(user, find:, replace:, expected_custom_html_sha256: expected_digest, result_custom_html_sha256: result_digest, **overrides)
    end

    it "restores the exact page when both digests hold" do
      page_before = current_page
      result = guarded_edit

      expect(result.success?).to be(true)
      expect(result.previous_custom_html).to eq(page_before)
      expect(Digest::SHA256.hexdigest(user.reload.custom_html)).to eq(result_digest)
      expect(user.custom_html).not_to include("<strong>")
    end

    [
      { expected_custom_html_sha256: "not-a-digest" },
      { result_custom_html_sha256: "ABCDEF" },
      { result_custom_html_sha256: nil },
      { expected_custom_html_sha256: nil },
    ].each do |override|
      it "refuses malformed or single checksums #{override.inspect} without writing" do
        page_before = current_page
        result = guarded_edit(**override)

        expect(result.error).to eq(described_class::INVALID_CHECKSUMS_ERROR)
        expect(user.reload.custom_html).to eq(page_before)
      end
    end

    it "refuses a stale page whose snippet still matches, without writing" do
      stale_digest = expected_digest
      user.update!(custom_html: current_page.sub("</section>", "<footer>Added later</footer></section>"))
      changed_page = user.reload.custom_html

      result = guarded_edit(expected_custom_html_sha256: stale_digest)

      expect(result.error).to eq(described_class::PAGE_CHANGED_ERROR)
      expect(user.reload.custom_html).to eq(changed_page)
    end

    it "refuses before saving when the sanitized result would not match the recorded original" do
      page_before = current_page
      # Transactional specs would hide a post-save rollback (the writer's Rollback is swallowed by
      # the outer example transaction), so this only holds if the check runs before the save.
      expect(user).not_to receive(:save!)

      result = guarded_edit(result_custom_html_sha256: "b" * 64)

      expect(result.error).to eq(described_class::RESULT_MISMATCH_ERROR)
      expect(user.reload.custom_html).to eq(page_before)
    end

    it "refuses a nonidempotent sanitized result without leaking a save through an outer transaction" do
      page_before = current_page
      # No known input breaks the sanitizer's idempotence, so every pass appends a marker.
      allow(Ai::PageSanitizer).to receive(:sanitize_with_report).and_wrap_original do |original, html|
        result = original.call(html)
        Ai::PageSanitizer::Result.new(html: "#{result.html}<!-- pass -->", report: result.report)
      end
      once = Ai::PageSanitizer.sanitize_with_report(page_before.sub(find) { replace }).html
      twice = Ai::PageSanitizer.sanitize_with_report(once).html
      expect(once).not_to eq(twice)
      check = described_class.check_guarded_edit(page_before, find:, replace:,
                                                              expected_custom_html_sha256: expected_digest,
                                                              result_custom_html_sha256: Digest::SHA256.hexdigest(once))
      expect(check.error).to eq(described_class::RESULT_MISMATCH_ERROR)

      user.class.transaction(requires_new: true) do
        result = guarded_edit(result_custom_html_sha256: Digest::SHA256.hexdigest(once))
        expect(result.error).to eq(described_class::RESULT_MISMATCH_ERROR)
      end
      expect(user.reload.custom_html).to eq(page_before)
    end

    it "checks the result digest against the sanitized output rather than the raw splice" do
      unsafe_replace = %(<p>Keep this instruction.</p><script src="https://evil.example.com/x.js"></script>)
      raw_splice = current_page.sub(find) { unsafe_replace }
      sanitized = Ai::PageSanitizer.sanitize_with_report(raw_splice).html.to_s
      expect(sanitized).not_to include("evil.example.com")

      expect(guarded_edit(replace: unsafe_replace, result_custom_html_sha256: Digest::SHA256.hexdigest(raw_splice)).error).to eq(described_class::RESULT_MISMATCH_ERROR)
      expect(guarded_edit(replace: unsafe_replace, result_custom_html_sha256: Digest::SHA256.hexdigest(sanitized)).success?).to be(true)
      expect(user.reload.custom_html).to eq(sanitized)
    end

    it "matches the snippet literally where a normal edit falls back to whitespace-tolerant matching" do
      user.update!(custom_html: "<section><p><strong>Keep this instruction.</strong></p></section>")
      nbsp_page = current_page

      guarded = described_class.edit!(user, find:, replace:,
                                            expected_custom_html_sha256: Digest::SHA256.hexdigest(nbsp_page),
                                            result_custom_html_sha256: Digest::SHA256.hexdigest("<section>#{replace}</section>"))
      expect(guarded.error).to eq(described_class::FIND_MISSING_ERROR)
      expect(user.reload.custom_html).to eq(nbsp_page)

      normal = described_class.edit!(user, find:, replace:)
      expect(normal.success?).to be(true)
      expect(user.reload.custom_html).to include(replace)
    end

    it "refuses a snippet that begins at two overlapping positions, without writing" do
      user.update!(custom_html: "<div>x</div><div>x</div><div>x</div>")
      page_before = current_page
      overlapping_find = "<div>x</div><div>x</div>"
      # String#scan would report this as one occurrence, because it consumes the match at offset 0 and
      # never tries offset 11 — the splice #sub performs.
      leftmost = Ai::PageSanitizer.sanitize_with_report(page_before.sub(overlapping_find) { "<div>x</div>" }).html.to_s

      result = described_class.edit!(user, find: overlapping_find, replace: "<div>x</div>",
                                           expected_custom_html_sha256: Digest::SHA256.hexdigest(page_before),
                                           result_custom_html_sha256: Digest::SHA256.hexdigest(leftmost))

      expect(result.error).to eq(described_class.find_ambiguous_error(2))
      expect(user.reload.custom_html).to eq(page_before)
    end
  end

  describe ".check_guarded_edit" do
    it "is a pure check that reports the same errors the write would" do
      page = "<section><p>Twice</p><p>Twice</p></section>"
      digest = Digest::SHA256.hexdigest(page)

      expect(described_class.check_guarded_edit(page, find: "<p>Twice</p>", replace: "", expected_custom_html_sha256: digest, result_custom_html_sha256: "a" * 64).error)
        .to eq(described_class.find_ambiguous_error(2))
      expect(described_class.check_guarded_edit(page, find: "", replace: "", expected_custom_html_sha256: digest, result_custom_html_sha256: "a" * 64).error)
        .to eq(described_class::FIND_MISSING_ERROR)
      expect(described_class.check_guarded_edit(page, find: "<p>Twice</p><p>Twice</p>", replace: "x" * Page::MAX_CUSTOM_HTML_LENGTH, expected_custom_html_sha256: digest, result_custom_html_sha256: "a" * 64).error)
        .to eq(described_class::LENGTH_ERROR)
    end

    it "counts overlapping snippet positions as ambiguous" do
      page = "<div>x</div><div>x</div><div>x</div>"
      digest = Digest::SHA256.hexdigest(page)
      # The digest of the splice #sub would perform, so the uniqueness check is the only thing that
      # can refuse this.
      result_digest = Digest::SHA256.hexdigest("<div>x</div><div>x</div>")

      expect(described_class.check_guarded_edit(page, find: "<div>x</div><div>x</div>", replace: "<div>x</div>", expected_custom_html_sha256: digest, result_custom_html_sha256: result_digest).error)
        .to eq(described_class.find_ambiguous_error(2))
    end
  end

  describe "composing a page section by section around a marker" do
    # Both halves of the incremental build have to hold: the marker survives the sanitizer, and one
    # splice inserts a section ahead of it and leaves it in place.
    let(:user) { create(:user) }
    let(:shell) do
      %(<section class="store"><h1 data-gumroad-field="name">Store</h1>) +
        %(<div id="products"></div><!-- gumroad:sections --><footer>Gumroad</footer></section>)
    end

    before do
      Feature.activate_user(:custom_html_pages, user)
      user.update!(custom_html: shell)
    end

    it "keeps the marker in the stored page" do
      expect(user.reload.custom_html).to include("<!-- gumroad:sections -->")
    end

    it "inserts a section ahead of the marker and leaves exactly one marker behind" do
      section = %(<section class="about"><h2>About</h2><p>Hello</p></section>)
      result = described_class.edit!(user, find: "<!-- gumroad:sections -->", replace: "#{section}<!-- gumroad:sections -->")

      expect(result.success?).to be(true)
      page = user.reload.custom_html
      # Nokogiri re-serializes the splice and may add whitespace between block elements.
      expect(page).to include(%(<section class="about">), "<h2>About</h2>")
      expect(page.index(%(<section class="about">))).to be < page.index("<!-- gumroad:sections -->")
      expect(page.scan("<!-- gumroad:sections -->").size).to eq(1)
    end
  end

  describe "pre-moderation outside with_lock" do
    let(:user) { create(:user) }

    before do
      Feature.activate_user(:custom_html_pages, user)
      Feature.activate(:content_moderation)
    end

    it "runs speculative moderation with moderation_preview: true before with_lock and skips duplicate moderation on save" do
      events = []
      preview_flags = []
      allow(ContentModeration::ModerateRecordService).to receive(:check) do |record, _entity_type, **_opts|
        events << :moderate
        preview_flags << record.moderation_preview
        ContentModeration::ModerateRecordService::CheckResult.new(passed: true, reasons: [])
      end
      allow(user).to receive(:with_lock).and_wrap_original do |original, *args, **kwargs, &block|
        events << :lock_enter
        original.call(*args, **kwargs, &block)
      ensure
        events << :lock_exit
      end

      result = described_class.replace!(user, "<section><p>Clean storefront</p></section>")

      expect(result.success?).to be(true)
      expect(events).to eq([:moderate, :lock_enter, :lock_exit])
      expect(preview_flags).to eq([true])
      expect(user.reload.page.pre_moderated_html_digest).to be_nil
    end

    it "confirms locked state before recording blocked admin notes and skips AI calls inside with_lock" do
      events = []
      allow(ContentModeration::ModerateRecordService).to receive(:check) do |record, _entity_type, **_opts|
        events << :moderate
        expect(record.moderation_preview).to eq(true)
        ContentModeration::ModerateRecordService::CheckResult.new(
          passed: false,
          reasons: ["adult_content: decision p=0.95"],
          deferred_comments: [{ reasons: ["adult_content: decision p=0.95"], blocked: true, rationale_context: nil }],
        )
      end
      allow(user).to receive(:with_lock).and_wrap_original do |original, *args, **kwargs, &block|
        events << :lock_enter
        original.call(*args, **kwargs, &block)
      ensure
        events << :lock_exit
      end
      expect(ContentModerationAdminCommentJob).to receive(:perform_async).once

      expect do
        described_class.replace!(user, "<section><p>Blocked content</p></section>")
      end.to raise_error(ActiveRecord::RecordInvalid, /adult content/i)

      expect(events).to eq([:moderate, :lock_enter, :lock_exit])
    end

    it "returns PAGE_CHANGED_ERROR without writing false admin notes when a guarded undo races a concurrent write" do
      allow(ContentModeration::ModerateRecordService).to receive(:check).and_return(
        ContentModeration::ModerateRecordService::CheckResult.new(passed: true, reasons: [])
      )
      user.update!(custom_html: "<section><p>Old</p><footer>v1</footer></section>")
      v1 = user.reload.custom_html
      expected_digest = Digest::SHA256.hexdigest(v1)
      result_digest = Digest::SHA256.hexdigest(Ai::PageSanitizer.sanitize_with_report(v1.sub("<p>Old</p>", "<p>New</p>")).html.to_s)

      allow(ContentModeration::ModerateRecordService).to receive(:check) do
        # Simulate another writer committing while speculative moderation runs outside the lock
        User.find(user.id).page.update_column(:custom_html, "<section><p>Old</p><footer>v2</footer></section>")
        ContentModeration::ModerateRecordService::CheckResult.new(
          passed: false,
          reasons: ["adult_content: decision p=0.95"],
          deferred_comments: [{ reasons: ["adult_content: decision p=0.95"], blocked: true, rationale_context: nil }],
        )
      end
      expect(ContentModerationAdminCommentJob).not_to receive(:perform_async)

      result = described_class.edit!(
        user,
        find: "<p>Old</p>",
        replace: "<p>New</p>",
        expected_custom_html_sha256: expected_digest,
        result_custom_html_sha256: result_digest,
      )

      expect(result.error).to eq(described_class::PAGE_CHANGED_ERROR)
    end

    it "re-moderates inside with_lock if a concurrent writer changed the page during pre-lock moderation" do
      allow(ContentModeration::ModerateRecordService).to receive(:check).and_return(
        ContentModeration::ModerateRecordService::CheckResult.new(passed: true, reasons: [])
      )
      user.update!(custom_html: "<section><p>Old</p><footer>v1</footer></section>")

      moderated_htmls = []
      allow(ContentModeration::ModerateRecordService).to receive(:check) do |record, _entity_type, **_opts|
        moderated_htmls << record.custom_html
        if moderated_htmls.size == 1
          User.find(user.id).page.update_column(:custom_html, "<section><p>Old</p><footer>v2</footer></section>")
        end
        ContentModeration::ModerateRecordService::CheckResult.new(passed: true, reasons: [])
      end

      result = described_class.edit!(user, find: "<p>Old</p>", replace: "<p>New</p>")

      expect(result.success?).to be(true)
      expect(moderated_htmls.size).to eq(2)
      expect(moderated_htmls.first).to include("v1")
      expect(moderated_htmls.second).to include("v2")
    end

    it "skips AI moderation completely for over-length HTML (> MAX_CUSTOM_HTML_LENGTH)" do
      oversized = "<p>#{"a" * Page::MAX_CUSTOM_HTML_LENGTH}</p>"
      expect(ContentModeration::ModerateRecordService).not_to receive(:check)

      expect do
        described_class.replace!(user, oversized)
      end.to raise_error(ActiveRecord::RecordInvalid)
    end
  end
end
