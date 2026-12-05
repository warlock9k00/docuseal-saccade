# frozen_string_literal: true

# Saccade, 2026-12-05: review of what signers entered, before the company countersigns.
# Pure Ruby (no Rails calls), syntax kept compatible with Ruby 2.6 so the tests run on the local machine:
#   ruby docs/infra/docuseal-tools/tests/saccade_review_test.rb
# Modification of DocuSeal 3.3.8 (AGPL-3.0); source: https://github.com/warlock9k00/docuseal-saccade.
require 'date'

module SaccadeReview
  # a required answer that says nothing: "test", "no", a dash, a zero
  PLACEHOLDER = %r{\A(?:test|тест|no|нет|none|n/?a|nil|null|asdf+|qwe(?:rty)?|abc|x+|-+|—+|–+|_+|\.+|\?+|0+)\z}i.freeze
  PERSON_NAME_FIELD = /full name|name of individual|print name/i.freeze
  LOGIN_FIELD = /login|user ?name|password/i.freeze
  DUE_FIELD = /\bdue\b/i.freeze
  CYRILLIC = /\p{Cyrillic}/.freeze
  EMAIL = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/.freeze
  ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/.freeze
  CHARACTER_CLASSES = [/[a-z]/, /[A-Z]/, /\d/, /[^A-Za-z0-9._-]/].freeze
  MIN_NAME_WORDS = 2
  SECRET_MIN_LENGTH = 8
  SECRET_CLASSES_IN_LOGIN = 3 # a login field: mixed case with digits is already suspicious
  SECRET_CLASSES_ANYWHERE = 4 # any other field: only a string with every class, so wallets and IDs pass
  DUE_SLACK_DAYS = 1 # the signing time is kept in UTC, the date in the form is local
  NOT_TYPED = %w[signature initials image file stamp payment].freeze # not text the signer typed
  TECHNICAL_FIELD = /consent|review before sending/i.freeze # ticks every signer gives, nothing to review
  MASK = '•'
  LABELS = {
    'placeholder' => { 'en' => 'looks like a placeholder, not an answer', 'ru' => 'заглушка вместо ответа' },
    'one_word_name' => { 'en' => 'one word — first name and surname expected', 'ru' => 'одно слово — нужны имя и фамилия' },
    'not_latin' => { 'en' => 'not in Latin letters', 'ru' => 'не латиницей' },
    'secret_like' => { 'en' => 'looks like a password — value hidden', 'ru' => 'похоже на пароль, значение скрыто' },
    'due_too_soon' => { 'en' => 'due date is on the signing day or right after it',
                        'ru' => 'срок оплаты — в день подписи или сразу после' },
    'differs_from_card' => { 'en' => 'differs from the contact card', 'ru' => 'не как в карточке контакта' }
  }.freeze

  module_function

  # Codes of what looks wrong in one answer; [] when nothing does.
  # context: 'signed_on' => 'YYYY-MM-DD' (day the signer completed), 'previous' => { field name => value the
  # signer's contact card had before this form changed it }.
  def flags(field, value, context = {})
    text = value.to_s.strip
    return [] if text.empty?

    case field['type']
    when 'text' then text_flags(field, text, context)
    when 'date' then date_flags(field, text, context)
    else []
    end
  end

  def text_flags(field, text, context)
    return ['placeholder'] if field['required'] == true && text.match?(PLACEHOLDER)

    name = field['name'].to_s
    found = []
    found << 'one_word_name' if name.match?(PERSON_NAME_FIELD) && text.split(/\s+/).size < MIN_NAME_WORDS
    found << 'not_latin' if text.match?(CYRILLIC)
    found << 'secret_like' if secret_like?(name, text)
    found << 'differs_from_card' if differs?(text, (context['previous'] || {})[name])
    found
  end

  def date_flags(field, text, context)
    signed_on = context['signed_on'].to_s
    return [] unless field['name'].to_s.match?(DUE_FIELD) && text.match?(ISO_DATE) && signed_on.match?(ISO_DATE)

    Date.iso8601(text) <= Date.iso8601(signed_on) + DUE_SLACK_DAYS ? ['due_too_soon'] : []
  end

  def secret_like?(field_name, text)
    return false if text.length < SECRET_MIN_LENGTH || text.match?(/\s/) || text.match?(EMAIL)

    classes = CHARACTER_CLASSES.count { |pattern| text.match?(pattern) }
    classes >= (field_name.match?(LOGIN_FIELD) ? SECRET_CLASSES_IN_LOGIN : SECRET_CLASSES_ANYWHERE)
  end

  def differs?(text, previous)
    previous = previous.to_s.strip
    return false if previous.empty?

    comparable(text) != comparable(previous)
  end

  # the same answer typed with other case, spacing or punctuation is the same answer
  def comparable(text)
    text.downcase.gsub(/[^[:alnum:]]+/, ' ').strip
  end

  # What one signer answered, in form order: [{ 'name', 'type', 'value', 'flags', 'previous'? }].
  def entries(fields, values, context = {})
    fields.map { |field| entry(field, values[field['uuid']], context) }.compact
  end

  def entry(field, value, context)
    return unless typed_by_signer?(field) && answered?(value)

    found = flags(field, value, context)
    shown = found.include?('secret_like') ? mask(value.to_s.strip) : display(value)
    result = { 'name' => field['name'].to_s, 'type' => field['type'].to_s, 'value' => shown, 'flags' => found }
    result['previous'] = context['previous'][field['name']].to_s.strip if found.include?('differs_from_card')
    result
  end

  def typed_by_signer?(field)
    !NOT_TYPED.include?(field['type']) && field['readonly'] != true && !field['name'].to_s.match?(TECHNICAL_FIELD)
  end

  def answered?(value)
    !(value.nil? || value == false || value == [] || value.to_s.strip.empty?)
  end

  def display(value)
    case value
    when true then 'yes'
    when Array then value.map(&:to_s).join(', ')
    else value.to_s.strip
    end
  end

  def mask(text)
    text[0] + MASK * (text.length - 1)
  end

  # Answers of every role that has a signer: [{ 'role', 'uuid', 'name', 'email', 'completed_at', 'entries' }].
  # options: 'except' => role uuid to leave out, 'previous' => { role uuid => { field name => old card value } }.
  def report(submission, options = {})
    fields = template_part(submission, :template_fields, :fields)
    previous = options['previous'] || {}
    template_part(submission, :template_submitters, :submitters).map do |role|
      next if role['uuid'] == options['except']

      signer = submission.submitters.find { |candidate| candidate.uuid == role['uuid'] }
      next unless signer

      context = { 'signed_on' => signed_on(signer), 'previous' => previous[role['uuid']] || {} }
      { 'role' => role['name'].to_s, 'uuid' => role['uuid'], 'name' => signer.name.to_s, 'email' => signer.email.to_s,
        'completed_at' => signer.completed_at,
        'entries' => entries(fields.select { |field| field['submitter_uuid'] == role['uuid'] }, signer.values || {}, context) }
    end.compact
  end

  # a submission keeps its own copy of the template's fields and roles; older ones may have it empty
  def template_part(submission, own, from_template)
    part = submission.public_send(own)
    part.nil? || part.empty? ? submission.template.public_send(from_template) : part
  end

  def signed_on(signer)
    signer.completed_at && signer.completed_at.utc.strftime('%Y-%m-%d')
  end

  def flag_count(report)
    report.sum { |role| role['entries'].sum { |item| item['flags'].size } }
  end

  # What a contact card held before this submission overwrote it: { field name => old value }.
  # history: the card's history as config/saccade_contacts.rb keeps it (newest first);
  # names_by_key: { card key => [names of that field in the templates] }.
  def previous_values(history, submission_id, names_by_key)
    Array(history).reverse.each_with_object({}) do |record, result|
      next unless record['by'] == 'form' && record['submission_id'].to_i == submission_id.to_i

      (record['changes'] || {}).each do |key, (old, _new)|
        old = old.to_s.strip
        next if old.empty?

        Array(names_by_key[key]).each { |name| result[name] ||= old }
      end
    end
  end

  # The same for every signer, read from the contact cards: { role uuid => { field name => old value } } —
  # the 'previous' option of report. cards: SaccadeContacts, for its FIELDS and find(account_id, email).
  def card_previous(submission, cards)
    names_by_key = cards::FIELDS.map { |key, (_label, names)| [key, names] }.to_h
    submission.submitters.map do |signer|
      card = cards.find(submission.account_id, signer.email)
      history = card && card.value.is_a?(Hash) ? card.value['history'] : nil
      [signer.uuid, previous_values(history, submission.id, names_by_key)]
    end.to_h
  end

  def label(code, lang)
    (LABELS[code.to_s] || {})[lang.to_s] || code.to_s
  end

  # The report as lines for the command line: `ds review` prints in Russian. A block may format the signing time
  # (the caller knows the time zone); without it the day is UTC.
  def lines(report)
    report.flat_map do |role|
      signed = role['completed_at']
      day = signed && (block_given? ? yield(signed) : signed.utc.strftime('%d.%m.%Y'))
      who = [role['name'].to_s.strip, "<#{role['email']}>"].reject(&:empty?).join(' ')
      ["  #{role['role']} — #{who}, #{day ? "подписано #{day}" : 'не подписано'}"] +
        role['entries'].map { |item| entry_line(item) }
    end
  end

  def entry_line(item)
    return "      #{item['name']}: #{item['value']}" if item['flags'].empty?

    notes = item['flags'].map do |code|
      code == 'differs_from_card' ? "#{label(code, 'ru')} (было: #{item['previous']})" : label(code, 'ru')
    end
    "    ! #{item['name']}: #{item['value']} — #{notes.join('; ')}"
  end
end
