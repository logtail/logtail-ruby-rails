module Logtail
  # The Logtail Logger behaves exactly like the standard Ruby `::Logger`, except that it supports a
  # transparent API for logging structured data and events.
  #
  # @example Basic logging
  #   logger.info "Payment rejected for customer #{customer_id}"
  #
  # @example Logging an event
  #   logger.info "Payment rejected", payment_rejected: {customer_id: customer_id, amount: 100}
  class Logger < ::Logger
    include ::ActiveSupport::LoggerThreadSafeLevel if defined?(::ActiveSupport::LoggerThreadSafeLevel)

    if defined?(::ActiveSupport::LoggerSilence)
      include ::ActiveSupport::LoggerSilence
    elsif defined?(::LoggerSilence)
      include ::LoggerSilence
    end

    # Logtail::Logger also works as ActiveSupport::BroadcastLogger
    def kind_of?(clazz)
      return true if defined?(::ActiveSupport::BroadcastLogger) && clazz == ::ActiveSupport::BroadcastLogger

      super(clazz)
    end
    alias is_a? kind_of?

    def broadcasts
      [self] + @extra_loggers
    end

    def broadcast_to(*io_devices_and_loggers)
      io_devices_and_loggers.each do |io_device_or_logger|
        extra_logger = is_a_logger?(io_device_or_logger) ? io_device_or_logger : self.class.new(io_device_or_logger)

        @extra_loggers << extra_logger
      end
    end

    def stop_broadcasting_to(io_device_or_logger)
      if is_a_logger?(io_device_or_logger)
        @extra_loggers.delete(io_device_or_logger)

        return
      end

      @extra_loggers = @extra_loggers.reject { |logger| ::ActiveSupport::Logger.logger_outputs_to?(logger, io_device_or_logger) }
    end

    def self.create_logger(*io_devices_and_loggers)
      logger = Logtail::Logger.new(*io_devices_and_loggers)

      # Rails applies config.log_level to Rails.logger while booting, but not to a logger added with broadcast_to later
      log_level = Rails.application.config.log_level if ENV['LOG_LEVEL'].blank? && Rails.application
      logger.level = ::ActiveSupport::Logger.const_get(log_level.to_s.upcase) if log_level

      tagged_logging_supported = Rails::VERSION::MAJOR >= 7 || Rails::VERSION::MAJOR == 6 && Rails::VERSION::MINOR >= 1
      logger = ::ActiveSupport::TaggedLogging.new(logger) if tagged_logging_supported

      logger
    end

    # Creates the logger that sends logs to Better Stack. The options go to Logtail::LogDevices::HTTP.new, e.g.
    # `ingesting_host:` and `verify_ssl:` (true by default, `false` turns off TLS certificate verification, e.g.
    # behind a proxy that intercepts TLS; logtail 0.1.24 and higher).
    def self.create_default_logger(source_token, options = {})
      # Handle backward-compatibility of argument names from v0.2.9
      options[:ingesting_host] ||= options[:telemetry_host] if options[:telemetry_host].present?
      options[:ingesting_port] ||= options[:telemetry_port] if options[:telemetry_port].present?
      options[:ingesting_scheme] ||= options[:telemetry_scheme] if options[:telemetry_scheme].present?

      if ENV['LOGTAIL_SKIP_LOGS'].present? || Rails.env.test?
        io_device = STDOUT
      elsif source_token.blank?
        # Don't break booting the app without the token, e.g. for `assets:precompile` in a Docker build
        @blank_source_token = true
        io_device = STDOUT
      else
        io_device = Logtail::LogDevices::HTTP.new(source_token, options)
        @better_stack_logger_created = true
      end

      logger = self.create_logger(io_device)

      if defined?(Sidekiq)
        require "logtail-rails/sidekiq"

        Sidekiq.configure_server do |config|
          logger = self.create_logger(io_device, config.logger) if config.logger.class == Sidekiq::Logger
          config.logger = logger
        end
      end

      # For Rails 8.1 and above, subscribe to the event system
      Logtail::Integrations::Rails::EventLogSubscriber.subscribe(logger) if Rails.respond_to?(:event)

      logger
    end

    class << self
      # What {create_default_logger} did, Logtail::Frameworks::Rails::Railtie warns about it once the app has booted
      #
      # @private
      attr_reader :blank_source_token, :better_stack_logger_created
    end
  end
end
