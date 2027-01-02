# frozen_string_literal: true

# Asynchronously screens UGC records (chat messages, reviews, review responses,
# user comments, and review videos) via `ContentModeration::UgcModerationService`.
# Leaves deduped non-blocking audit notes on `:flag`/`:review`/`:reject` verdicts.
class ModerateUgcRecordJob
  include Sidekiq::Job
  # Release the uniqueness lock once execution starts so edits committed during a run re-enqueue.
  sidekiq_options queue: :low, retry: 3, lock: :until_executing

  FEATURE_FLAG = :decision_model_ugc_moderation

  SUPPORTED_SURFACES = {
    "CommunityChatMessage" => :community_chat_message,
    "ProductReview" => :product_review,
    "ProductReviewResponse" => :product_review_response,
    "Comment" => :comment,
    "ProductReviewVideo" => :product_review_video,
  }.freeze

  def initialize(moderation_service: nil)
    @moderation_service = moderation_service
  end

  def perform(record_class_name, record_id)
    return unless Feature.active?(FEATURE_FLAG)

    surface = SUPPORTED_SURFACES[record_class_name.to_s]
    if surface.nil?
      Rails.logger.warn("ModerateUgcRecordJob: unsupported record class #{record_class_name.inspect}")
      return
    end

    record = find_record(record_class_name.to_s, record_id)
    return if record.nil?
    return if skip_record?(record, surface)

    if surface == :product_review_video
      moderate_review_video(record)
    else
      moderate_text_record(record, surface)
    end
  rescue DecisionModels::ConfigurationError => e
    Rails.logger.warn("ModerateUgcRecordJob skipped (unconfigured) for #{record_class_name} ##{record_id}: #{e.message}")
    nil
  rescue DecisionModels::TransportError => e
    Rails.logger.warn("ModerateUgcRecordJob transient error for #{record_class_name} ##{record_id}: #{e.class}: #{e.message}")
    raise
  rescue DecisionModels::Error => e
    ErrorNotifier.notify(e, context: { record_class: record_class_name, record_id: record_id }) if defined?(ErrorNotifier)
    Rails.logger.error("ModerateUgcRecordJob failed for #{record_class_name} ##{record_id}: #{e.class}: #{e.message}")
    nil
  end

  private
    def moderation_service
      @moderation_service ||= ContentModeration::UgcModerationService.new
    end

    def resolve_record_class(record_class_name)
      case record_class_name
      when "CommunityChatMessage" then CommunityChatMessage
      when "ProductReview" then ProductReview
      when "ProductReviewResponse" then ProductReviewResponse
      when "Comment" then Comment
      when "ProductReviewVideo" then ProductReviewVideo
      end
    end

    def find_record(record_class_name, record_id)
      record_class = resolve_record_class(record_class_name)
      return nil if record_class.nil?

      record = record_class.find_by(id: record_id)
      return nil if record.nil?
      return nil if record.respond_to?(:deleted?) && record.deleted?

      record
    end

    def skip_record?(record, surface)
      case surface
      when :comment
        # Never moderate internal admin/risk notes or team-member notes.
        return true unless record.try(:comment_type) == Comment::COMMENT_TYPE_USER_SUBMITTED
        return true if record.try(:author)&.try(:is_team_member?)

        record.try(:content).blank?
      when :community_chat_message
        record.try(:content).blank?
      when :product_review, :product_review_response
        record.try(:message).blank?
      else
        false
      end
    end

    def moderate_text_record(record, surface)
      result = moderation_service.moderate(record, surface: surface)

      if result.flagged? || result.review?
        leave_admin_note(
          record: record,
          surface: surface,
          verdict: result.action,
          flags: result.flags,
        )
      end

      if surface == :product_review && result.reports_broken_file?
        log_broken_file_signal(record)
      end

      result
    end

    def moderate_review_video(record)
      result = moderation_service.moderate(record, surface: :product_review_video)

      if result.rejected? || result.review?
        leave_admin_note(
          record: record,
          surface: :product_review_video,
          verdict: result.verdict,
          flags: result.flags,
        )
      end

      result
    end

    def leave_admin_note(record:, surface:, verdict:, flags:)
      flag_list = Array(flags).map(&:to_s).uniq.sort.join(", ")
      target_user_id, guest_authored = resolve_audit_target(record, surface)

      # Omit raw user text and volatile probabilities from both logs and audit notes
      # so doxxing PII never leaks to logs and exact-content dedup holds across retries.
      Rails.logger.warn(
        "[UGC][#{verdict.to_s.upcase}] record=#{record.class.name}##{record.id} " \
        "surface=#{surface} flags=[#{flag_list}] guest=#{guest_authored}"
      )

      return if target_user_id.blank?

      prefix = guest_authored ? "[Guest UGC] " : ""
      note = "#{prefix}UGC moderation (#{verdict}) on #{record.class.name} ##{record.id}: #{flag_list}"
      ContentModerationAdminCommentJob.perform_async(target_user_id, note)
    rescue StandardError => e
      Rails.logger.error("ModerateUgcRecordJob failed to enqueue admin note for #{record.class.name} ##{record.id}: #{e.message}")
    end

    def log_broken_file_signal(record)
      Rails.logger.warn(
        "[UGC][URGENT_BROKEN_FILE] record=ProductReview##{record.id} " \
        "product_id=#{record.try(:link_id)} seller_id=#{record.try(:link).try(:user_id)} " \
        "rating=#{record.try(:rating)}"
      )
    end

    # Returns `[user_id, guest_authored]`. When a guest buyer/commenter has no User
    # account, attaches the note to the seller's timeline tagged as guest UGC so the
    # seller is never misattributed as the author.
    def resolve_audit_target(record, surface)
      case surface
      when :community_chat_message
        user_id = record.try(:user_id)
        return [user_id, false] if user_id.present?

        [record.try(:community).try(:seller_id), true]
      when :product_review
        purchaser_id = record.try(:purchase).try(:purchaser_id)
        return [purchaser_id, false] if purchaser_id.present?

        [record.try(:link).try(:user_id), true]
      when :product_review_response
        [record.try(:user_id) || record.try(:product_review).try(:link).try(:user_id), false]
      when :comment
        author_id = record.try(:author_id) || record.try(:purchase).try(:purchaser_id)
        return [author_id, false] if author_id.present?

        fallback_id = record.try(:commentable).try(:seller_id) ||
          record.try(:commentable).try(:user_id) ||
          (record.try(:commentable_type) == "User" ? record.try(:commentable_id) : nil)
        [fallback_id, true]
      when :product_review_video
        review = record.try(:product_review)
        purchaser_id = review.try(:purchase).try(:purchaser_id)
        return [purchaser_id, false] if purchaser_id.present?

        [review.try(:link).try(:user_id), true]
      end
    end
end
