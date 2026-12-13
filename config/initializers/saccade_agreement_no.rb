# frozen_string_literal: true

# Saccade, 2026-12-09: the NDA number is put in by the server, not asked from the company.
# The NDA templates print "No SMH-INC-NDA-2026-<PROJECT>-" and leave the end to the company on countersignature
# (field "Agreement No.", optional). In practice it was always left empty, so the server fills it in.
# Now:
#  - the company's signing form has no "Agreement No." step (submit_form/_submission_form.html.erb drops the field);
#  - when the company completes (signing form or the batch page /to-sign, both go through Submitters::SubmitValues),
#    an empty "Agreement No." of that signer gets the next number of its project: 01, 02, … (two digits, more if needed).
# Projects: templates printing the same prefix share one sequence; which templates share one is site data, kept in
# config/saccade_texts.yml (agreement_no_groups: template id -> project key; 2026-12-13, that file is not published).
# Any other template with such a field — its own sequence. If the file has no agreement_no_groups, no number is put in
# (an empty number is better than a duplicate) and the error is in the log. Test copies (TEST audit, docuseal-tools/clone.rb) are separate templates: their own sequence, real
# numbers are not used up. A number already entered by hand stays. Check: docuseal-tools/tests/agreement_no_check.rb.
module SaccadeAgreementNo
  FIELD = 'Agreement No.'

  module_function

  def fields_of(submission)
    submission.template_fields.presence || submission.template&.fields || []
  end

  # the field's uuid if this signer fills "Agreement No." in this submission
  def field_uuid(submitter)
    fields_of(submitter.submission).find { |f| f['name'] == FIELD && f['submitter_uuid'] == submitter.uuid }&.dig('uuid')
  end

  # template id -> project key, from the texts file (re-read when it changes)
  def groups
    g = SaccadeI18n.texts['agreement_no_groups']
    raise 'agreement_no_groups missing in config/saccade_texts.yml' unless g.is_a?(Hash) && g.any?

    g.to_h { |k, v| [k.to_i, v.to_s] }
  end

  def group_template_ids(template_id)
    all = groups
    key = all[template_id]
    key ? all.select { |_, v| v == key }.keys : [template_id]
  end

  def next_number(submitter)
    ids = group_template_ids(submitter.submission.template_id)
    used = Submission.where(template_id: ids).includes(:submitters).flat_map do |sub|
      uuids = fields_of(sub).select { |f| f['name'] == FIELD }.map { |f| f['uuid'] }
      sub.submitters.flat_map { |s| uuids.map { |u| s.values[u].to_s[/\A\d+\z/]&.to_i } }
    end
    format('%02d', (used.compact.max || 0) + 1)
  end

  # before the company's completion is saved: the number goes into the signer's values, so the signed PDF has it
  def assign!(submitter, params)
    return unless params.respond_to?(:[]) && params[:completed].to_s == 'true'

    uuid = field_uuid(submitter)
    return unless uuid

    sent = params[:values].respond_to?(:[]) ? params[:values][uuid] : nil
    return if sent.present? || submitter.values[uuid].present?

    params[:values].delete(uuid) if params[:values].respond_to?(:delete)
    submitter.values[uuid] = next_number(submitter)
  rescue StandardError => e
    Rails.logger.error("[saccade_agreement_no] submitter #{submitter&.id}: #{e.class}: #{e.message}") # fail loud in the log; signing goes on
  end

  # the signing form: no "Agreement No." step for the signer who would fill it
  def form_fields(fields, submitter)
    fields.reject { |f| f['name'] == FIELD && f['submitter_uuid'] == submitter.uuid }
  end

  # 2026-12-11: the signing page draws the signer's own fields only through the form, and the form has no number step,
  # so the company saw an empty box before and after signing (the PDF had the number). The company's own page now shows
  # the number it got or, before signing, the number it will get. Returns [field, value] or nil.
  def own_page_number(submitter)
    uuid = field_uuid(submitter)
    return unless uuid

    field = fields_of(submitter.submission).find { |f| f['uuid'] == uuid }
    [field, submitter.values[uuid].presence || next_number(submitter)]
  rescue StandardError => e
    Rails.logger.error("[saccade_agreement_no] page number, submitter #{submitter&.id}: #{e.class}: #{e.message}")
    nil
  end
end

Rails.application.config.after_initialize do
  Submitters::SubmitValues.singleton_class.prepend(Module.new do
    define_method(:call) do |submitter, params, *args, **kwargs|
      SaccadeAgreementNo.assign!(submitter, params)
      super(submitter, params, *args, **kwargs)
    end
  end)
end
