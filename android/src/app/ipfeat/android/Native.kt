package app.ipfeat.android

object Native {
    init {
        System.loadLibrary("ipfeat")
    }

    @JvmStatic external fun start(generation: Long, fd: Int, config: String, dns: String): String
    @JvmStatic external fun stop(generation: Long)
    @JvmStatic external fun update(generation: Long, rules: String): String
    @JvmStatic external fun reload(generation: Long, config: String): String
    @JvmStatic external fun validate(config: String): String
    @JvmStatic external fun resetQR(): Long
    @JvmStatic external fun qrFrame(generation: Long, data: ByteArray, width: Int, height: Int): String

    @JvmStatic fun protectSocket(generation: Long, fd: Int): Boolean =
        IpFeatVpn.forGeneration(generation)?.protect(fd) == true

    @JvmStatic fun findOwner(generation: Long, protocol: Int, source: String, destination: String): String =
        IpFeatVpn.forGeneration(generation)?.findOwner(protocol, source, destination).orEmpty()

    @JvmStatic fun askRoute(generation: Long, identity: String, destination: String, every: Boolean): String =
        IpFeatVpn.forGeneration(generation)?.askRoute(identity, destination).orEmpty()
}
