package app.ipfeat.android

object Native {
    init {
        System.loadLibrary("ipfeat")
    }

    @JvmStatic external fun start(generation: Long, fd: Int, config: String, dns: String, serviceDns: String, connectionLog: Boolean): String
    @JvmStatic external fun stop(generation: Long)
    @JvmStatic external fun update(generation: Long, rules: String): String
    @JvmStatic external fun reload(generation: Long, config: String): String
    @JvmStatic external fun setConnectionLog(generation: Long, enabled: Boolean)
    @JvmStatic external fun drainConnectionLog(generation: Long): String
    @JvmStatic external fun topTraffic(generation: Long): String
    @JvmStatic external fun traffic(generation: Long): String
    @JvmStatic external fun probeServerSSH(generation: Long, host: String, port: Int, proof: String): String
    @JvmStatic external fun removeServer(generation: Long, request: String, proof: String): String
    @JvmStatic external fun installServer(generation: Long, request: String, proof: String, amd64: ByteArray, arm64: ByteArray): String
    @JvmStatic external fun activationExpiration(proof: String): Long
    @JvmStatic external fun validate(config: String): String
    @JvmStatic external fun encodeQRS(name: String, config: String): String
    @JvmStatic external fun renderQR(frame: String): String
    @JvmStatic external fun resetQR(): Long
    @JvmStatic external fun qrFrame(generation: Long, data: ByteArray, width: Int, height: Int): String

    @JvmStatic fun protectSocket(generation: Long, fd: Int): Boolean =
        IpFeatVpn.forGeneration(generation)?.protect(fd) == true

    @JvmStatic fun findOwner(generation: Long, protocol: Int, source: String, destination: String): String =
        IpFeatVpn.forGeneration(generation)?.findOwner(protocol, source, destination).orEmpty()

    @JvmStatic fun askRoute(generation: Long, identity: String, destination: String, every: Boolean): String =
        IpFeatVpn.forGeneration(generation)?.askRoute(identity, destination).orEmpty()
}
