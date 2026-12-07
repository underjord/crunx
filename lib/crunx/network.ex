defmodule Crunx.Network do
  @moduledoc """
  Behaviour for container networking.

  Crunx doesn't create interfaces, bridges or firewall rules. What it gives
  you is the place to do so. A network provider gets to change the spec
  before the container is created, typically one of:

    * join a network namespace it has already prepared
      (`Crunx.Spec.namespace(spec, :network, path)`)
    * add `:create_runtime` and `:poststop` hooks that set up and tear down
      interfaces around the container's lifetime (`Crunx.Spec.hook/4`). Hooks
      get the container state including its pid on stdin, so they can move a
      veth end into `/proc/<pid>/ns/net`.
    * bind mount an `/etc/resolv.conf` and `/etc/hosts`

  A provider is given to `Crunx.Container` as `network: {module, arg}`.
  `:host` and `:none` are shorthand for the two built-in providers
  `Crunx.Network.Host` and `Crunx.Network.None`.

  ## Example

      defmodule MyApp.BridgeNetwork do
        @behaviour Crunx.Network

        @impl true
        def configure(spec, id, opts) do
          netns = "/var/run/netns/" <> id
          :ok = MyApp.Net.create_netns_with_veth(netns, opts[:bridge], opts[:address])
          {:ok, Crunx.Spec.namespace(spec, :network, netns), netns}
        end

        @impl true
        def release(_id, netns), do: MyApp.Net.delete_netns(netns)
      end
  """

  @doc """
  Adjust the spec for container `id` and do any host-side setup that has to
  exist before the container is created.

  The returned state is handed back to `c:release/2`.
  """
  @callback configure(spec :: Crunx.Spec.t(), id :: String.t(), arg :: term()) ::
              {:ok, Crunx.Spec.t(), state :: term()} | {:error, term()}

  @doc """
  Called after the container is gone, including when it failed to start.
  """
  @callback release(id :: String.t(), state :: term()) :: any()
end

defmodule Crunx.Network.None do
  @moduledoc """
  A new, empty network namespace: only a loopback interface, and it is down.
  (Kernels with tunnel drivers built in also add their fallback devices such
  as `sit0` to every namespace.)

  This is also what `Crunx.Spec.new/1` gives you without any provider.
  """
  @behaviour Crunx.Network

  @impl Crunx.Network
  def configure(spec, _id, _arg), do: {:ok, Crunx.Spec.namespace(spec, :network), nil}

  @impl Crunx.Network
  def release(_id, _state), do: :ok
end

defmodule Crunx.Network.Host do
  @moduledoc """
  Share the host's network namespace. No isolation, no setup.

  With `resolv_conf: true` (the default) the host's `/etc/resolv.conf` is
  bind mounted read-only into the container if it exists.

      network: :host
      network: {Crunx.Network.Host, resolv_conf: false}
  """
  @behaviour Crunx.Network

  @impl Crunx.Network
  def configure(spec, _id, arg) do
    opts = if is_list(arg), do: arg, else: []
    spec = Crunx.Spec.share_namespace(spec, :network)

    spec =
      if Keyword.get(opts, :resolv_conf, true) and File.regular?("/etc/resolv.conf") do
        Crunx.Spec.bind(spec, "/etc/resolv.conf", "/etc/resolv.conf", [:ro, :nosuid, :nodev])
      else
        spec
      end

    {:ok, spec, nil}
  end

  @impl Crunx.Network
  def release(_id, _state), do: :ok
end

defmodule Crunx.Network.Namespace do
  @moduledoc """
  Join an existing network namespace by path.

      network: {Crunx.Network.Namespace, "/var/run/netns/blue"}

  Whatever created the namespace keeps owning it. Nothing is torn down when
  the container exits.
  """
  @behaviour Crunx.Network

  @impl Crunx.Network
  def configure(spec, _id, path) when is_binary(path) do
    if File.exists?(path) do
      {:ok, Crunx.Spec.namespace(spec, :network, path), nil}
    else
      {:error, {:netns_not_found, path}}
    end
  end

  @impl Crunx.Network
  def release(_id, _state), do: :ok
end
