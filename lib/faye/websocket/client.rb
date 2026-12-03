require 'forwardable'
require 'ipaddr'

module Faye
  class WebSocket

    class Client
      extend Forwardable
      include API

      DEFAULT_PORTS    = { 'http' => 80, 'https' => 443, 'ws' => 80, 'wss' => 443 }.freeze
      SECURE_PROTOCOLS = ['https', 'wss'].freeze
      IPV6_HOST_REGEX = /\[.*\]/.freeze

      def_delegators :@driver, :headers, :status

      def initialize(url, protocols = nil, options = {})
        @url = url
        @uri = URI.parse(@url)

        super(options) {
          ::WebSocket::Driver.client(self,
            :max_length => options[:max_length],
            :protocols => protocols,
            :binary_data_format => options[:binary_data_format]
          )
        }

        proxy       = options.fetch(:proxy, {})
        @endpoint   = URI.parse(proxy[:origin] || @url)
        port        = @endpoint.port || DEFAULT_PORTS[@endpoint.scheme]
        @origin_tls = options.fetch(:tls, {})
        @socket_tls = proxy[:origin] ? proxy.fetch(:tls, {}) : @origin_tls

        configure_proxy(proxy)

        EventMachine.connect(host(@endpoint), port, Connection) do |conn|
          conn.parent = self
        end
      rescue => error
        on_network_error(error)
      end

    private

      def host(uri)
        if IPV6_HOST_REGEX.match?(uri.host) && IPAddr.new(uri.host).ipv6?
          uri.host.gsub(/\[|\]/, '')
        else
          uri.host
        end
      end

      def configure_proxy(proxy)
        return unless proxy[:origin]

        @proxy = @driver.proxy(proxy[:origin])
        @proxy.on(:error) { |error| @driver.emit(:error, error) }

        if headers = proxy[:headers]
          headers.each { |name, value| @proxy.set_header(name, value) }
        end

        @proxy.on(:connect) do
          @proxy = nil
          @driver.start unless start_tls(@uri, @origin_tls)
        end
      end

      def start_tls(uri, options)
        return false unless SECURE_PROTOCOLS.include?(uri.scheme)

        tls_options = { :sni_hostname => host(uri), :verify_peer => true }.merge(options)
        @ssl_verifier = SslVerifier.new(uri.host, tls_options)
        @stream.start_tls(tls_options)

        true
      end

      def on_connect(stream)
        @stream = stream

        worker = @proxy || @driver
        worker.start unless start_tls(@endpoint, @socket_tls)
      end

      def on_network_error(error)
        emit_error("Network error: #{ @url }: #{ error.message }")
        finalize_close
      end

      def ssl_verify_peer(cert)
        @ssl_verifier.ssl_verify_peer(cert)
      rescue => error
        on_network_error(error)
      end

      def ssl_handshake_completed
        @ssl_verifier.ssl_handshake_completed
        worker = @proxy || @driver
        worker.start
      rescue => error
        on_network_error(error)
      end

      module Connection
        attr_accessor :parent

        def connection_completed
          parent.__send__(:on_connect, self)
        end

        def ssl_verify_peer(cert)
          parent.__send__(:ssl_verify_peer, cert)
        end

        def ssl_handshake_completed
          parent.__send__(:ssl_handshake_completed)
        end

        def receive_data(data)
          parent.__send__(:parse, data)
        end

        def unbind(error = nil)
          parent.__send__(:emit_error, error) if error
          parent.__send__(:finalize_close)
        end

        def write(data)
          send_data(data) rescue nil
        end
      end
    end

  end
end
