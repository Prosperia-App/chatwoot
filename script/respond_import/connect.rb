# Connects the sales WhatsApp number to the inbox the import filled, so new messages continue the imported threads.
# MODE=check (default) only reads. MODE=connect goes live. MODE=disconnect undoes it. See README.md.
module RespondImport
  class Connect
    PLACEHOLDER = { 'respond_import' => true, 'agent_reply_time_window' => 1,
                    'agent_reply_time_window_message' => 'Historial de Respond.io: el número todavía no está conectado a Chatwoot.' }.freeze

    def initialize(env)
      @mode = env.fetch('MODE', 'check')
      @account = Account.find(env.fetch('CHATWOOT_ACCOUNT_ID', 1))
      @phone_number_id = env.fetch('PHONE_NUMBER_ID')
      @waba_id = env.fetch('WABA_ID')
      @token_inbox_id = env.fetch('TOKEN_INBOX_ID')
    end

    def run
      raise ArgumentError, "unknown MODE #{@mode}" unless %w[check connect disconnect].include?(@mode)

      @inbox = @account.conversations.where("identifier LIKE 'respond:whatsapp:%'").first!.inbox
      log "mode #{@mode} · inbox #{@inbox.name} (id #{@inbox.id}, #{@inbox.channel_type}, #{@inbox.conversations.count} conversations)"
      send(@mode)
    end

    private

    def check
      app = meta_app
      log "token belongs to app #{app['name']} (#{app['id']})"
      if live?
        log 'the number is already connected to this inbox'
      else
        preview = validate
        log "number #{preview[:display_phone_number]} (#{preview[:verified_name]}): ready, token can send and read templates"
      end
      log "agents in the inbox: #{@inbox.members.map(&:name).join(', ')}"
      log "apps receiving this number's messages: #{subscribed_apps}"
    end

    # The channel is saved before Meta is told to deliver: Meta checks the webhook at once, and no message may
    # arrive without an inbox to land in.
    def connect
      check
      attached = !live?
      attached ? attach_channel(validate) : use_messaging_account
      # is_coexistence skips registering the number again: it already is, and that could cut Respond.io off.
      Whatsapp::WebhookSetupService.new(@inbox.channel, @waba_id, token, is_coexistence: true).perform
      log "connected. apps receiving this number's messages: #{subscribed_apps}"
    rescue StandardError => e
      log "FAILED: #{e.message}"
      disconnect if attached && live?
      raise
    end

    # Messages received meanwhile stay. The other apps on the number are not touched.
    def disconnect
      return log('the number is not connected to this inbox') unless live?

      channel = @inbox.channel
      stop_delivery
      ActiveRecord::Base.transaction do
        use_channel(Channel::Api.create!(account: @account, additional_attributes: PLACEHOLDER))
        channel.delete # not destroy: that would take the inbox with it
      end
      log "disconnected. apps receiving this number's messages: #{subscribed_apps}"
    end

    def attach_channel(preview)
      placeholder = @inbox.channel
      ActiveRecord::Base.transaction do
        use_channel(Channel::Whatsapp.create!(
                      account: @account, phone_number: preview[:display_phone_number], provider: 'whatsapp_cloud',
                      provider_config: { 'api_key' => token, 'phone_number_id' => @phone_number_id,
                                         'business_account_id' => @waba_id, 'source' => 'manual_setup_v2' }
                    ))
        placeholder.delete
      end
      log "inbox now uses #{@inbox.channel.phone_number}, #{@inbox.channel.message_templates.size} templates"
    end

    # A provider's messaging account can refuse every other app, so ours replaces it. The old subscription stays.
    def use_messaging_account
      channel = @inbox.channel
      return if channel.provider_config['business_account_id'] == @waba_id

      channel.update!(provider_config: channel.provider_config.merge('business_account_id' => @waba_id))
      channel.sync_templates
      log "inbox now uses messaging account #{@waba_id}, #{channel.reload.message_templates.size} templates"
    end

    def use_channel(channel)
      @inbox.update_columns(channel_id: channel.id, channel_type: channel.class.name, updated_at: Time.current)
      @inbox = Inbox.find(@inbox.id)
      @account.update_cache_key('inbox')
    end

    def stop_delivery
      meta.clear_phone_number_callback_override(@phone_number_id)
      meta.unsubscribe_app_from_waba(@waba_id)
    end

    def live? = @inbox.channel.is_a?(Channel::Whatsapp)

    def validate
      Whatsapp::ManualSetupValidationService.new(waba_id: @waba_id, phone_number_id: @phone_number_id, access_token: token).perform
    end

    def token = @account.inboxes.find(@token_inbox_id).channel.provider_config.fetch('api_key')

    def meta = @meta ||= Whatsapp::FacebookApiClient.new(token)

    def subscribed_apps
      meta.fetch_subscribed_apps(@waba_id).fetch('data', []).map { |app| app.dig('whatsapp_business_api_data', 'name') }.join(', ')
    end

    def meta_app
      HTTParty.get("#{Whatsapp::FacebookApiClient::BASE_URI}/v22.0/app", headers: { 'Authorization' => "Bearer #{token}" }).parsed_response
    end

    def log(text) = puts("[connect] #{text}")
  end
end

$stdout.sync = true
RespondImport::Connect.new(ENV).run
