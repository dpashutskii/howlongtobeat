require 'net/http'
require 'openssl'
require 'uri'
require 'zlib'

module HowLongToBeat
  # Paced HTTP transport for HLTB. Every request waits until at least
  # `min_interval` seconds have passed since the previous one, however the
  # caller loops. 2xx and 404 come back as a Response; 429 raises
  # RateLimitedError; HLTB's bot challenge raises BlockedError; anything else
  # raises RequestError, so a failure can never look like "not found".
  class Http
    Response = Struct.new(:code, :body)

    # An honest User-Agent that names the library and where to find it. HLTB's
    # Fastly setup (since 2026-12-09) serves its JavaScript challenge to
    # browser User-Agents that run no JavaScript and to any User-Agent
    # containing "ruby", but lets a self-identifying client through. So:
    # "-rb", not "-ruby", and keep the "(+URL)" contact.
    USER_AGENT = "howlongtobeat-rb/#{VERSION} (+https://github.com/dpashutskii/howlongtobeat)".freeze
    BASE_URL = 'https://howlongtobeat.com'

    # Fastly's "Client Challenge" page, which HLTB started serving to scripts
    # on 2026-12-09 in place of any page or API response, with status 200.
    CHALLENGE_MARKERS = ['/_fs-ch-', '<title>Client Challenge</title>'].freeze

    NETWORK_ERRORS = [
      Timeout::Error, IOError, EOFError, SocketError, SystemCallError,
      OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::ProtocolError, Zlib::Error
    ].freeze

    def initialize(min_interval: 2.0, open_timeout: 5, read_timeout: 10,
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                   sleeper: ->(seconds) { sleep(seconds) })
      @min_interval = min_interval
      @open_timeout = open_timeout
      @read_timeout = read_timeout
      @clock = clock
      @sleeper = sleeper
      @mutex = Mutex.new
      @last_request_at = nil
    end

    def get(url, headers = {})
      uri = URI(url)
      perform(uri, Net::HTTP::Get.new(uri.request_uri, default_headers.merge(headers)))
    end

    def post(url, headers, body)
      uri = URI(url)
      request = Net::HTTP::Post.new(uri.request_uri, default_headers.merge(headers))
      request.body = body
      perform(uri, request)
    end

    private

    def perform(uri, request)
      pace!
      # Disable Net::HTTP's silent retry (max_retries: 1 by default) so every request,
      # including automatic retries after transient errors, goes through pace!.
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                     max_retries: 0,
                                                     open_timeout: @open_timeout,
                                                     read_timeout: @read_timeout) do |connection|
        connection.request(request)
      end
      to_response(uri, response)
    rescue *NETWORK_ERRORS => e
      raise RequestError, "#{request.method} #{uri.path} failed: #{e.class}: #{e.message}"
    end

    def to_response(uri, response)
      code = response.code.to_i
      raise RateLimitedError, "HLTB rate limited #{uri.path} (429)" if code == 429

      body = response.body.to_s
      if challenge?(body)
        raise BlockedError.new("HLTB served a bot challenge for #{uri.path.empty? ? '/' : uri.path}", status: code)
      end

      return Response.new(code, body) if (200..299).cover?(code) || code == 404

      raise RequestError.new("HLTB returned #{code} for #{uri.path}", status: code)
    end

    def challenge?(body)
      CHALLENGE_MARKERS.any? { |marker| body.include?(marker) }
    end

    def pace!
      @mutex.synchronize do
        if @last_request_at
          wait = @min_interval - (@clock.call - @last_request_at)
          @sleeper.call(wait) if wait.positive?
        end
        @last_request_at = @clock.call
      end
    end

    def default_headers
      { 'User-Agent' => USER_AGENT, 'Referer' => BASE_URL, 'Origin' => BASE_URL, 'Accept' => '*/*' }
    end
  end
end
