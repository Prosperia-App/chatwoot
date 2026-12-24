# frozen_string_literal: true

# Respond.io -> Chatwoot importer for WhatsApp contacts and conversations. Safe to re-run: it adds what is new, refreshes what changed in
# Respond.io and never deletes anything or overwrites what someone edited in Chatwoot.
#
# Runs inside a Chatwoot container (it needs its models):  bundle exec rails runner import.rb
# How to run it on Railway: README.md in this folder.
#
#   RESPOND_TOKEN        Respond.io API token (read only calls)
#   CHATWOOT_ACCOUNT_ID  default 1
#   LIMIT                import only the first N contacts (try-out)
#   CONTACT_IDS          import only these Respond.io contact ids, comma separated
#   USER_ALIASES         respond@mail=chatwoot@mail,... when an agent has another email in Chatwoot
#   WORKERS, RESPOND_RATE, SKIP_MEDIA=1

require 'net/http'
require 'tempfile'
require 'base64'

$stdout.sync = true

module RespondImport
  API = 'https://api.respond.io/v2'
  CDN = 'https://cdn.chatapi.net/'
  INBOX_NAME = 'Ventas WhatsApp'
  LOCK_ID = 7_265_737_001
  MAX_FILE = 100.megabytes
  FILE_TYPES = %w[image audio video].freeze
  STATUS_ORDER = %w[sent delivered read failed].freeze
  SOURCE_NAMES = { 'broadcast' => 'Difusión (Respond)', 'workflow' => 'Automatización (Respond)', 'ai_agent' => 'Agente IA (Respond)',
                   'api' => 'API (Respond)', 'echo' => 'Enviado desde la app' }.freeze
  EXTRA_ATTRIBUTES = {
    'tipo_de_contacto' => 'Tipo de contacto', 'tipo_de_cliente' => 'Tipo de cliente',
    'agendo_llamada_por' => 'Agendó llamada por', 'reporte_de_estado' => 'Reporte de estado',
    'asignado_en_respond' => 'Asignado en Respond'
  }.freeze

  # Read-only Respond.io client. One request slot shared by all threads: the API limit (5/s) is shared
  # with the CRM's own polling.
  class Client
    def initialize(token)
      @token = token
      @gap = 1.0 / (ENV['RESPOND_RATE'].presence || 4).to_f
      @mutex = Mutex.new
      @next_at = 0.0
    end

    def contacts
      return to_enum(:contacts) unless block_given?

      paginate('/contact/list?limit=100', { search: '', timezone: 'UTC', filter: { '$and': [] } }) { |c| yield c }
    end

    def contact(id) = request("/contact/id:#{id}")
    def channels = paginate('/space/channel?limit=50').to_a
    def users = paginate('/space/user?limit=50').to_a
    def messages(contact_id) = paginate("/contact/id:#{contact_id}/message/list?limit=50&includeComments=true").to_a

    private

    def paginate(path, body = nil)
      return to_enum(:paginate, path, body) unless block_given?

      cursor = nil
      loop do
        page = request(cursor ? "#{path}&cursorId=#{CGI.escape(cursor)}" : path, body)
        Array(page['items']).each { |item| yield item }
        following = page.dig('pagination', 'next').presence or break
        nxt = CGI.parse(URI(following).query.to_s)['cursorId'].first
        break if nxt.blank? || nxt == cursor

        cursor = nxt
      end
    end

    def request(path, body = nil, attempt = 0)
      wait_slot
      uri = URI(API + path)
      req = (body ? Net::HTTP::Post : Net::HTTP::Get).new(uri, 'Accept' => 'application/json', 'Content-Type' => 'application/json')
      req['Authorization'] = "Bearer #{@token}"
      req.body = body.to_json if body
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 60) { |http| http.request(req) }
      return JSON.parse(res.body) if res.is_a?(Net::HTTPSuccess)
      raise "Respond.io #{res.code}: #{res.body.to_s[0, 200]}" unless (res.code == '429' || res.code.to_i >= 500) && attempt < 6

      pause((res['Retry-After'].presence || 2**attempt).to_f)
      request(path, body, attempt + 1)
    rescue Timeout::Error, SystemCallError, SocketError, OpenSSL::SSL::SSLError, EOFError => e
      raise if attempt >= 6

      pause(2**attempt)
      Rails.logger.warn("respond-import retry: #{e.class}")
      request(path, body, attempt + 1)
    end

    def wait_slot
      at = @mutex.synchronize do
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        slot = [now, @next_at].max
        @next_at = slot + @gap
        slot - now
      end
      sleep(at) if at.positive?
    end

    def pause(seconds)
      @mutex.synchronize { @next_at = [@next_at, Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds].max }
    end
  end

  # Drops background jobs instead of queueing them.
  class NullAdapter
    def enqueue(*) = nil
    def enqueue_at(*) = nil
    def enqueue_all(jobs) = jobs.size
    def enqueue_after_transaction_commit? = false
  end

  # Turns one Respond.io item (message or comment) into plain values.
  class Item
    attr_reader :raw, :inner

    def initialize(raw)
      @raw = raw
      @inner = raw['message'].is_a?(Hash) ? raw['message'] : {}
    end

    def comment? = raw['type'] == 'comment'
    def id = (comment? ? "comment:#{raw['commentId']}" : raw['messageId'].to_s)
    def wamid = raw['channelMessageId'].presence
    # The WhatsApp id when there is one, the same Chatwoot stores for live messages: they never overlap and
    # customers can quote old messages. An outgoing message can get it after its first import, hence both.
    def source_id = wamid || fallback_source_id
    def fallback_source_id = "respond:#{id}"
    def source_ids = [wamid, fallback_source_id].compact

    # A WhatsApp message id carries the customer's WhatsApp number, which may differ from the phone in the contact
    # (Argentina 549..., Mexico 521...). It is the number Chatwoot receives and sends to.
    def whatsapp_number
      wamid.to_s.start_with?('wamid.') ? Base64.decode64(wamid.delete_prefix('wamid.'))[/\d{8,15}/n] : nil
    end
    def type = inner['type'].to_s
    def incoming? = !comment? && raw['traffic'] == 'incoming'
    def sender = raw['sender'].to_h
    def reply_to = raw.dig('replyTo', 'id').presence&.to_s || inner.dig('reaction', 'mId').presence
    def media = inner['attachment'] || inner['sticker'] || header_media

    # The ids are the creation time in microseconds; the API has no date field.
    def time
      first_status = statuses.filter_map { |s| s['timestamp'].presence&.to_i }.min
      return Time.zone.at(first_status / 1000.0) if first_status

      Time.zone.at((comment? ? raw['commentId'] : raw['messageId']).to_i / 1_000_000.0)
    end

    def status
      STATUS_ORDER.select { |s| statuses.any? { |x| x['value'] == s } }.last || 'sent'
    end

    def error = statuses.find { |s| s['value'] == 'failed' }&.dig('message')

    def text
      return raw['text'].to_s if comment?

      case type
      when 'text' then inner['text'].to_s
      when 'attachment', 'sticker' then media.to_h['description'].to_s
      when 'whatsapp_template' then template_text
      when 'quick_reply' then [inner['title'], *Array(inner['replies']).map { |r| "[#{r}]" }].compact_blank.join("\n")
      when 'contact' then contact_text
      when 'location' then "📍 #{[inner['address'], inner['latitude'], inner['longitude']].compact_blank.join(', ')}"
      when 'email' then [inner['subject'], inner['text']].compact_blank.join("\n\n")
      when /call/i then call_text
      when 'reaction' then inner.dig('reaction', 'emoji').presence || 'Quitó su reacción'
      else other_text
      end
    end

    def template_name = inner.dig('template', 'name')

    private

    def statuses = Array(raw['status']).grep(Hash)

    def components = Array(inner.dig('template', 'components')).grep(Hash)

    def header_media
      param = components.find { |c| c['type'].to_s.casecmp?('header') }.to_h['parameters']
      param = Array(param).grep(Hash).find { |p| FILE_TYPES.include?(p['type']) || p['type'] == 'document' } or return
      file = param[param['type']].to_h
      return if file['link'].blank?

      { 'type' => param['type'], 'url' => file['link'], 'fileName' => file['filename'] }
    end

    def template_text
      lines = components.flat_map do |c|
        next Array(c['buttons']).map { |b| "[#{[b['text'], b['url']].compact_blank.join(': ')}]" } if c['type'].to_s.casecmp?('buttons')

        values = Array(c['parameters']).map { |p| p.is_a?(Hash) ? p['text'].to_s : p.to_s }
        c['text'].to_s.gsub(/\{\{(\d+)\}\}/) { |match| values[Regexp.last_match(1).to_i - 1].presence || match }
      end
      lines.compact_blank.join("\n\n").presence || "[Plantilla: #{template_name}]"
    end

    def contact_text
      card = inner['contact'].to_h
      "👤 #{[card['firstName'], card['lastName'], card['phone']].compact_blank.join(' ')}"
    end

    def call_text
      call = inner['call'].to_h.merge(inner.slice('status', 'callStatus', 'duration', 'callDuration').compact)
      status = (call['status'] || call['callStatus'] || statuses.last&.dig('value')).to_s
      seconds = (call['duration'] || call['callDuration']).to_i
      length = "#{seconds / 60} min #{seconds % 60} s" if seconds.positive?
      ["📞 Llamada #{incoming? ? 'entrante' : 'saliente'}", status, length].compact_blank.join(' · ')
    end

    # Unknown types keep whatever readable text and links they carry.
    def other_text
      found = []
      walk = lambda do |node|
        case node
        when Hash then node.each { |k, v| v.is_a?(String) && %w[text title url link].include?(k) ? found << v : walk.call(v) }
        when Array then node.each(&walk)
        end
      end
      walk.call(inner)
      ["[Mensaje de tipo #{type.presence || 'desconocido'}]", *found.uniq].join("\n")
    end
  end

  class Runner
    def initialize
      @account = Account.find(ENV.fetch('CHATWOOT_ACCOUNT_ID', 1))
      @client = Client.new(ENV.fetch('RESPOND_TOKEN'))
      @stats = Hash.new(0)
      @failures = []
      @mutex = Mutex.new
      @contact_mutex = Mutex.new
      @skip_media = ENV['SKIP_MEDIA'] == '1'
    end

    def run
      with_lock do
        silence_side_effects
        prepare
        contacts = pick_contacts
        log "contacts to process: #{contacts.size}"
        process(contacts)
        report(contacts.size)
      end
    end

    private

    def log(text) = puts("[respond-import] #{text}")
    def count(key, amount = 1) = @mutex.synchronize { @stats[key] += amount }

    # Two runs at once would fight over the same records.
    def with_lock
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raise 'another import is running' unless conn.select_value("SELECT pg_try_advisory_lock(#{LOCK_ID})")

        begin
          yield
        ensure
          conn.select_value("SELECT pg_advisory_unlock(#{LOCK_ID})")
        end
      end
    end

    # Only in this process: no webhooks, notifications, automations, reports or background jobs for old history.
    def silence_side_effects
      Rails.configuration.dispatcher.define_singleton_method(:dispatch) { |*| nil }
      adapter = NullAdapter.new
      ActiveJob::Base.queue_adapter = adapter
      ActiveJob::Base.descendants.each { |job| job.queue_adapter = adapter }
    end

    def prepare
      @whatsapp_channels = @client.channels.select { |c| c['source'].to_s.include?('whatsapp') }.pluck('id')
      @respond_users = @client.users.index_by { |u| u['id'] }
      aliases = ENV['USER_ALIASES'].to_s.split(',').to_h { |pair| pair.split('=').map { |v| v.strip.downcase } }
      by_email = @account.users.index_by { |u| u.email.downcase }
      @users = @respond_users.transform_values { |u| by_email[aliases[u['email'].to_s.downcase] || u['email'].to_s.downcase] }
      log "agents matched: #{@users.values.compact.uniq.size}, without Chatwoot user: #{@users.count { |_, u| u.nil? }}"
      EXTRA_ATTRIBUTES.each do |key, name|
        @account.custom_attribute_definitions.find_or_create_by!(attribute_key: key, attribute_model: :contact_attribute) do |d|
          d.attribute_display_name = name
          d.attribute_display_type = :text
        end
      end
      @inbox = find_inbox || create_inbox
      log "inbox: #{@inbox.name} (id #{@inbox.id}, #{@inbox.channel_type})"
    end

    # Channels already removed from Respond.io are recognised by the message id.
    def whatsapp?(item)
      item.comment? || @whatsapp_channels.include?(item.raw['channelId']) || item.wamid.to_s.start_with?('wamid.')
    end

    # Found through its conversations too: once the number is connected the inbox has a WhatsApp channel.
    def find_inbox
      Channel::Api.where(account_id: @account.id).find { |c| c.additional_attributes.to_h['respond_import'] }&.inbox ||
        @account.conversations.where("identifier LIKE 'respond:whatsapp:%'").first&.inbox
    end

    # Placeholder until the sales number is connected to this same inbox. The reply window stops agents from
    # answering into nowhere meanwhile. One conversation per customer, so new messages continue the imported one.
    def create_inbox
      channel = Channel::Api.create!(account: @account, additional_attributes: {
                                       respond_import: true, agent_reply_time_window: 1,
                                       agent_reply_time_window_message: 'Historial de Respond.io. Se podrá responder cuando se conecte el número.'
                                     })
      @account.inboxes.create!(channel: channel, name: INBOX_NAME, enable_auto_assignment: false,
                               lock_to_single_conversation: true).tap do |inbox|
        @account.users.each { |user| inbox.inbox_members.find_or_create_by!(user: user) }
      end
    end

    def pick_contacts
      ids = ENV['CONTACT_IDS'].to_s.split(',').compact_blank
      return ids.map { |id| @client.contact(id) } if ids.any?

      limit = ENV['LIMIT'].to_i
      list = limit.positive? ? @client.contacts.first(limit) : @client.contacts.to_a
      list.uniq { |c| c['id'] }
    end

    def process(contacts)
      queue = Queue.new
      contacts.each { |c| queue << c }
      queue.close
      started = Time.current
      Array.new((ENV['WORKERS'].presence || 4).to_i) do
        Thread.new do
          while (contact = queue.pop)
            Rails.application.executor.wrap { import(contact) }
            done = @mutex.synchronize { @stats['contacts done'] += 1 }
            log "#{done}/#{contacts.size} · #{@stats['messages added']} messages · #{(Time.current - started).round}s" if (done % 50).zero?
          end
        end
      end.each(&:join)
    end

    def import(data)
      items = @client.messages(data['id']).map { |raw| Item.new(raw) }.select { |i| whatsapp?(i) }.uniq(&:source_id).sort_by(&:time)
      number = items.reverse_each.lazy.filter_map(&:whatsapp_number).first || phone_of(data)&.delete('+')
      return count('contacts skipped (no WhatsApp)') if number.nil?

      contact_inbox = @contact_mutex.synchronize { upsert_contact(data, number) }
      return if items.empty?

      items.each { |item| count("type #{item.comment? ? 'comment' : item.type}") }
      last = import_conversation(contact_inbox, data, items)
      contact = contact_inbox.contact
      contact.update_columns(last_activity_at: last) if contact.last_activity_at.nil? || contact.last_activity_at < last
    rescue StandardError => e
      @mutex.synchronize { @failures << [data['id'], "#{e.class}: #{e.message}"[0, 300]] }
    end

    # ---- contacts ----

    def phone_of(data) = data['phone'].to_s.match?(/\A\+[1-9]\d{1,14}\z/) ? data['phone'] : nil

    def upsert_contact(data, number)
      phone = phone_of(data) || "+#{number}"
      email = data['email'].to_s.strip.downcase.then { |e| e.match?(Devise.email_regexp) ? e : nil }
      contact_inbox = @inbox.contact_inboxes.find_by(source_id: number)
      contact = contact_inbox&.contact || linked_contact(data['id']) || @account.contacts.find_by(phone_number: phone) || same_email(email)
      count(contact ? 'contacts matched' : 'contacts created')
      contact ||= @account.contacts.new(name: '', created_at: Time.zone.at(data['created_at'].to_i))

      merge_fields(contact, data, phone, email)
      contact.save! if contact.changed?
      add_labels(contact, data['tags'])
      contact_inbox || ContactInbox.create!(inbox: @inbox, contact: contact, source_id: number)
    end

    # Two customers with different phones can share an email: those stay as two contacts.
    def same_email(email) = email && @account.contacts.from_email(email).then { |c| c if c&.phone_number.blank? }

    def linked_contact(respond_id)
      @account.contacts.find_by("jsonb_exists(additional_attributes -> 'respond', :id)", id: respond_id.to_s)
    end

    # A value changes only when it is empty or is still what the last import wrote, so edits made in Chatwoot stay.
    def merge_fields(contact, data, phone, email)
      previous = contact.additional_attributes.to_h.dig('respond', data['id'].to_s).to_h
      core = { 'name' => [data['firstName'], data['lastName']].compact_blank.join(' ').squish[0, 255].presence || phone || email || "Respond #{data['id']}",
               'phone_number' => phone, 'email' => email }
      core.each do |key, value|
        next unless replace?(contact[key], previous[key], value)
        next if key != 'name' && @account.contacts.where.not(id: contact.id).exists?(key => value)

        contact[key] = value
      end
      contact.blocked = true if data['isBlocked'] && !previous['blocked']

      custom = custom_values(data)
      contact.custom_attributes = contact.custom_attributes.to_h.merge(
        custom.select { |key, value| replace?(contact.custom_attributes.to_h[key], previous.dig('custom', key), value) }
      )
      snapshot = core.compact.merge('custom' => custom, 'blocked' => data['isBlocked'] == true, 'status' => data['status'],
                                    'fields' => raw_fields(data), 'tags' => Array(data['tags'])).compact
      extra = contact.additional_attributes.to_h
      extra['country'] ||= data['countryCode'] if data['countryCode'].present?
      contact.additional_attributes = extra.merge('respond' => extra['respond'].to_h.merge(data['id'].to_s => snapshot))
    end

    def replace?(current, previous, value)
      value.present? && current != value && (current.blank? || current == previous)
    end

    def raw_fields(data)
      Array(data['custom_fields']).to_h { |f| [f['name'], f['value'].to_s.strip] }.reject { |_, v| v.blank? || v == 'undefined' }
    end

    def custom_values(data)
      f = raw_fields(data)
      assignee = data['assignee'].to_h
      { 'etapa' => data['lifecycle'],
        'sistema' => f['sistema_contable'] || f['sistema_contable_10_clientes'],
        'clientes' => f['n_de_clientes'] || f['cuantos_clientes_manejas_mensualmente'] || f['50_clientes'] || f['49_25_clientes'] || f['24_clientes'],
        'empleados' => f['cuantos_empleados_o_colaboradores_tienes'],
        'tipo_de_contacto' => f['tipo_de_contacto'], 'tipo_de_cliente' => f['tipo_de_cliente'],
        'agendo_llamada_por' => f['agendo_llamada_por'], 'reporte_de_estado' => f['reporte_de_estado'],
        'asignado_en_respond' => [assignee['firstName'], assignee['lastName']].compact_blank.join(' ') }
        .compact_blank.transform_values { |v| readable(v)[0, 1500] }
    end

    def readable(value) = value.include?('_') ? value.tr('_', ' ').delete_suffix('.').squish.upcase_first : value

    def add_labels(contact, tags)
      titles = Array(tags).map { |t| I18n.transliterate(t.to_s).downcase.gsub(/[^a-z0-9_]+/, '-').gsub(/\A[-_]+|-+\z/, '') }
      titles = titles.select { |t| t.length > 1 } - contact.label_list
      return if titles.empty?

      titles.each { |title| @account.labels.find_or_create_by!(title: title) { |l| l.show_on_sidebar = true } }
      contact.label_list.add(titles)
      contact.save!
    end

    # ---- conversations and messages ----

    def import_conversation(contact_inbox, data, items)
      conversation = conversation_for(contact_inbox, data, items)
      items, known = split_known(items, conversation)
      return items.last&.time || conversation.last_activity_at if items.empty?

      fresh = items.reject { |item| known.key?(item) }
      fresh.each_slice(200) { |batch| Message.insert_all!(batch.map { |item| message_row(conversation, contact_inbox.contact, item) }) }
      count('messages added', fresh.size)
      count('messages already there', known.size)

      stored = conversation.messages.where(source_id: items.flat_map(&:source_ids)).reorder(nil)
                           .includes(attachments: { file_attachment: :blob }).index_by(&:source_id)
      messages = items.index_with { |item| stored[item.source_id] || stored.fetch(item.fallback_source_id) }
      link_replies(messages)
      refresh_status(known)
      refresh_placeholders(known)
      messages.each { |item, message| store_media(item, message) } unless @skip_media
      touch_conversation(conversation, items.last.time)
      items.last.time
    end

    # Messages stored in another conversation (a live inbox) are left alone.
    def split_known(items, conversation)
      found = Message.where(account_id: @account.id, source_id: items.flat_map(&:source_ids)).reorder(nil).index_by(&:source_id)
      known = items.filter_map { |item| (m = item.source_ids.filter_map { |id| found[id] }.first) && [item, m] }.to_h
      elsewhere = known.reject { |_, message| message.conversation_id == conversation.id }
      count('messages already live', elsewhere.size)
      [items - elsewhere.keys, known.except(*elsewhere.keys)]
    end

    def conversation_for(contact_inbox, data, items)
      existing = contact_inbox.conversations.last
      return existing if existing

      last = items.last.time
      conversation = @account.conversations.create!(
        inbox: @inbox, contact: contact_inbox.contact, contact_inbox: contact_inbox, status: :resolved, created_at: items.first.time,
        identifier: "respond:whatsapp:#{contact_inbox.source_id}"
      )
      # Set directly: a normal update would add "assigned to" activity messages dated today.
      conversation.update_columns(status: Conversation.statuses[:resolved], assignee_id: @users[data.dig('assignee', 'id')]&.id,
                                  waiting_since: nil, first_reply_created_at: items.find { |i| !i.incoming? && !i.comment? }&.time,
                                  last_activity_at: last, updated_at: last)
      count('conversations created')
      conversation
    end

    # Imported history counts as read, unless the conversation already has live messages.
    def touch_conversation(conversation, last)
      changes = { last_activity_at: [conversation.last_activity_at, last].compact.max }
      unless conversation.messages.exists?("NOT jsonb_exists(messages.additional_attributes, 'respond')")
        changes.merge!(agent_last_seen_at: last, assignee_last_seen_at: last)
      end
      conversation.update_columns(changes)
    end

    def message_row(conversation, contact, item)
      sender = item.incoming? ? contact : @users[item.sender['userId']]
      text = text_of(item)
      { account_id: @account.id, inbox_id: conversation.inbox_id, conversation_id: conversation.id,
        message_type: Message.message_types[item.incoming? ? :incoming : :outgoing], content_type: Message.content_types[:text],
        content: text, processed_message_content: text, private: item.comment?, status: Message.statuses[item.status],
        sender_type: sender&.class&.polymorphic_name, sender_id: sender&.id, source_id: item.source_id,
        content_attributes: { external_error: item.error }.compact,
        additional_attributes: { sender_name: (sender_name(item) unless sender), respond: message_origin(item) }.compact,
        created_at: item.time, updated_at: item.time }
    end

    def sender_name(item)
      user = @respond_users[item.sender['userId']]
      name = [user['firstName'], user['lastName']].compact_blank.join(' ') if user
      name.presence || SOURCE_NAMES[item.sender['source']] || 'Exagente (Respond)'
    end

    def message_origin(item)
      { message_id: item.id, channel_id: item.raw['channelId'], sender: item.sender['source'], user_id: item.sender['userId'],
        workflow_id: item.sender['workflowId'], broadcast_id: item.sender['broadcastHistoryId'], template: item.template_name,
        type: item.type.presence, reactions: item.raw['reaction'].presence,
        raw: (item.inner if item.type.match?(/call|unsupported/i)) }.compact
    end

    def link_replies(messages)
      by_id = messages.flat_map { |item, message| [[item.id, message], [item.wamid, message]] }.to_h
      messages.each do |item, message|
        next unless item.reply_to && (target = by_id[item.reply_to])
        next if message.content_attributes['in_reply_to'] == target.id

        message.update_columns(content_attributes: message.content_attributes.merge('in_reply_to' => target.id))
      end
    end

    # sent -> delivered -> read may have moved since the last import. Never touches a message received live.
    def refresh_status(known)
      known.each do |item, message|
        next if item.incoming? || item.comment? || message.status == item.status || !message.additional_attributes.to_h.key?('respond')

        message.update_columns(status: Message.statuses[item.status])
        count('statuses refreshed')
      end
    end

    # Types an earlier version of this script could not read.
    def refresh_placeholders(known)
      known.each do |item, message|
        text = text_of(item)
        next if text == message.content || !message.content.to_s.start_with?('[Mensaje de tipo ')

        message.update_columns(content: text, processed_message_content: text)
        count('placeholders fixed')
      end
    end

    # Respond.io's links stop working when the account closes, so the files are copied. A failed download leaves a
    # note in the message and is tried again on the next run.
    def store_media(item, message)
      media = item.media.to_h
      return if media['url'].blank? || !message.additional_attributes.to_h.key?('respond') || message.attachments.any? { |a| a.file.attached? }

      type = FILE_TYPES.include?(media['type']) ? media['type'] : 'file'
      name = media['fileName'].presence || File.basename(media['url'].split('?').first).presence || 'archivo'
      text = text_of(item)
      download(media['url']) do |file, content_type|
        blob = ActiveStorage::Blob.create_and_upload!(io: file, filename: name, identify: false, metadata: { identified: true, analyzed: true },
                                                      content_type: media['mimeType'].presence || media['mime'].presence || content_type)
        message.attachments.create!(account_id: @account.id, file_type: type, file: blob, created_at: item.time)
      end
      message.update_columns(content: text, processed_message_content: text) if message.content != text
      count('files copied')
    rescue StandardError => e
      count('files failed')
      @mutex.synchronize { @failures << ["file #{item.id}", "#{e.class}: #{e.message}"[0, 200]] }
      note = [text, "[Archivo no disponible: #{name}]"].compact_blank.join("\n")
      message.update_columns(content: note, processed_message_content: note) if message.content != note
    end

    def text_of(item) = item.text.delete("\u0000")[0, 150_000].presence

    def download(url, redirects = 3, &)
      uri = URI.parse(Addressable::URI.parse(url.start_with?('http') ? url : CDN + url).normalize.to_s)
      raise "not https: #{uri.host}" unless uri.is_a?(URI::HTTPS)

      Tempfile.create('respond', binmode: true) do |file|
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 60) do |http|
          http.request(Net::HTTP::Get.new(uri)) do |res|
            if res.is_a?(Net::HTTPRedirection) && redirects.positive?
              return download(URI.join(uri, res['Location']).to_s, redirects - 1, &)
            end
            raise "HTTP #{res.code}" unless res.is_a?(Net::HTTPSuccess)

            size = 0
            res.read_body do |chunk|
              raise 'file too big' if (size += chunk.bytesize) > MAX_FILE

              file.write(chunk)
            end
            file.rewind
            yield file, res.content_type
          end
        end
      end
    end

    def report(total)
      log 'done'
      types, totals = @stats.except('contacts done').partition { |key, _| key.start_with?('type ') }.map(&:to_h)
      log({ contacts: total }.merge(totals).to_json)
      log "in Respond.io: #{types.transform_keys { |key| key.delete_prefix('type ') }.to_json}"
      log "failures: #{@failures.size}"
      @failures.first(50).each { |id, error| log "  #{id} → #{error}" }
      exit 1 if @failures.any? { |id, _| !id.to_s.start_with?('file') }
    end
  end
end

RespondImport::Runner.new.run
