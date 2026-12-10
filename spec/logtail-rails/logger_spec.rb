require "spec_helper"

RSpec.describe Logtail::Logger, :rails_23 => true do
  describe "#silence" do
    let(:io) { StringIO.new }
    let(:logger) { Logtail::Logger.create_logger(io) }

    it "should silence the logs" do
      logger.silence do
        logger.info("test")
      end

      expect(io.string).to eq("")
    end

    it "should support tags by default" do
      skip("TaggedLogging is supported in Rails 6.1 and higher") if Rails::VERSION::STRING < "6.1"

      logger.tagged("tag1", "tag2").info("test")

      expect(io.string).to include(',"tags":["tag1","tag2"],')
    end

    it "should support formatted data" do
      logger.info("test", nested: { bool: true, text: "abc" }, code: 1234)

      expect(io.string).to include(',"nested":{"bool":true,"text":"abc"},"code":1234,')
    end

    it "should filter sensitive parameters by default" do
      skip("ParameterFilter is supported in Rails 6.0 and higher") if Rails::VERSION::STRING < "6.0"

      Rails.application.config.filter_parameters = [:secret]

      logger.info("test", secret: "top_secret_token")
      logger.info("test", public_info: "public_info")
      logger.info("test", north_pole: { secret: "Santa" })

      expect(io.string).to include(',"secret":"[FILTERED]",')
      expect(io.string).to include(',"public_info":"public_info",')
      expect(io.string).to include(',"north_pole":{"secret":"[FILTERED]"},')
    end

    it "should be considered a broadcast logger in Rails 7.1" do
      expect(logger.is_a?(::Logger)).to eq(true)
      expect(logger).to be_kind_of(::Logger)

      expect(logger.is_a?(::Logtail::Logger)).to eq(true)
      expect(logger).to be_kind_of(::Logtail::Logger)

      if Rails::VERSION::STRING >= "7.1"
        expect(logger.is_a?(::ActiveSupport::BroadcastLogger)).to eq(true)
        expect(logger).to be_kind_of(::ActiveSupport::BroadcastLogger)
      end

      expect(logger.is_a?(::Rails::Application)).to eq(false)
      expect(logger).to_not be_kind_of(::Rails::Application)
    end

    it "should be able to start and stop broadcast" do
      expect(::ActiveSupport::Logger.logger_outputs_to?(logger, STDOUT)).to eq(false)
      expect(logger.broadcasts.length).to eq(1)

      logger.broadcast_to(STDOUT)

      # Logger.logger_outputs_to? didn't work correctly for broadcasting loggers before, skip the assert
      # see https://github.com/rails/rails/pull/49417/files#r1340736648
      expect(::ActiveSupport::Logger.logger_outputs_to?(logger, STDOUT)).to eq(true) if Rails::VERSION::STRING >= "7.1"
      expect(logger.broadcasts.length).to eq(2)

      logger.stop_broadcasting_to(STDOUT)

      expect(::ActiveSupport::Logger.logger_outputs_to?(logger, STDOUT)).to eq(false)
      expect(logger.broadcasts.length).to eq(1)
    end

    it "should be able to start and stop broadcast to a logger" do
      expect(::ActiveSupport::Logger.logger_outputs_to?(logger, STDOUT)).to eq(false)
      expect(logger.broadcasts.length).to eq(1)

      additional_logger = Logger.new(STDOUT)
      logger.broadcast_to(additional_logger)

      # Logger.logger_outputs_to? didn't work correctly for broadcasting loggers before, skip the assert
      # see https://github.com/rails/rails/pull/49417/files#r1340736648
      expect(::ActiveSupport::Logger.logger_outputs_to?(logger, STDOUT)).to eq(true) if Rails::VERSION::STRING >= "7.1"
      expect(logger.broadcasts.length).to eq(2)

      logger.stop_broadcasting_to(additional_logger)

      expect(::ActiveSupport::Logger.logger_outputs_to?(logger, STDOUT)).to eq(false)
      expect(logger.broadcasts.length).to eq(1)
    end
  end

  describe ".create_default_logger" do
    let(:log_double) { instance_double("Sidekiq::Logger") }

    before do
      allow(Logtail::Logger).to receive(:create_logger).and_return(log_double)
    end

    it "should return the newly created logger" do
      res = Logtail::Logger.create_default_logger("foo")

      expect(res).to eq(log_double)
    end

    it "passes verify_ssl to the HTTP log device" do
      allow(Rails.env).to receive(:test?).and_return(false)
      expect(Logtail::LogDevices::HTTP).to receive(:new).with("foo", hash_including(verify_ssl: false)).and_return(StringIO.new)

      Logtail::Logger.create_default_logger("foo", verify_ssl: false)
    ensure
      Logtail::Logger.instance_variable_set(:@better_stack_logger_created, nil)
    end

    it "should not load Sidekiq if it hasn't been required" do
      Logtail::Logger.create_default_logger("foo")

      expect(defined?(Sidekiq)).to be nil
    end

    it "should configure the Sidekiq server to use a logtail logger when required" do
      skip "Skipping test because Sidekiq 7.3 is not available for Ruby #{RUBY_VERSION}" if RUBY_VERSION < '2.7.0'

      require 'sidekiq/testing'
      require 'sidekiq/cli'

      Logtail::Logger.create_default_logger("foo")

      expect(Sidekiq.logger).to eq(log_double)
    end

    context "when called more than once" do
      let(:io) { StringIO.new }

      # spec_helper.rb makes every EventLogSubscriber log to Rails.logger
      around(:each) do |example|
        with_rails_logger(Logtail::Logger.new(io)) { example.run }
      end

      it "should log each Rails.event once" do
        skip("Rails.event exists in Rails 8.1 and higher") unless Rails.respond_to?(:event)

        Logtail::Logger.create_default_logger("foo")
        Logtail::Logger.create_default_logger("foo")
        Rails.event.notify("logger_spec.created", id: 1)

        expect(io.string.lines.grep(/logger_spec\.created/).length).to eq(1)
      end
    end

    context "with config.log_level" do
      around(:each) do |example|
        log_level = Rails.application.config.log_level
        Rails.application.config.log_level = :info
        example.run
        Rails.application.config.log_level = log_level
      end

      before do
        allow(Logtail::Logger).to receive(:create_logger).and_call_original
      end

      # Rails sets config.log_level on Rails.logger, but not on a logger added with broadcast_to after boot
      it "should use it as the level" do
        logger = Logtail::Logger.create_default_logger("foo")

        expect(logger.level).to eq(::Logger::INFO)
      end

      it "should prefer the LOG_LEVEL environment variable" do
        ENV["LOG_LEVEL"] = "warn"
        logger = Logtail::Logger.create_default_logger("foo")
        ENV.delete("LOG_LEVEL")

        expect(logger.level).to eq(::Logger::WARN)
      end
    end
  end
end
