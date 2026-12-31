package zx.azenith.ipc

import android.annotation.SuppressLint
import android.os.IBinder
import android.os.Parcel
import android.util.Log

/** Fork-only RPCs, see archdaemon/src/fork_ipc.rs. */
object ForkIpc {
    private const val SERVICE = "azenith.daemon"
    private const val DESCRIPTOR = "zx.azenith.ipc.IAZenithDaemon"
    private const val TX_BASE = IBinder.FIRST_CALL_TRANSACTION + 1000
    private const val TX_SET_TOGGLE = TX_BASE

    @SuppressLint("PrivateApi", "DiscouragedPrivateApi")
    private fun daemon(): IBinder? =
        Class.forName("android.os.ServiceManager")
            .getMethod("getService", String::class.java)
            .invoke(null, SERVICE) as? IBinder

    fun setToggle(key: String, value: String): Boolean =
        runCatching {
            val binder = daemon() ?: return false
            val data = Parcel.obtain()
            val reply = Parcel.obtain()
            try {
                data.writeInterfaceToken(DESCRIPTOR)
                data.writeString(key)
                data.writeString(value)
                binder.transact(TX_SET_TOGGLE, data, reply, 0)
                reply.readException()
                reply.readInt() == 1
            } finally {
                reply.recycle()
                data.recycle()
            }
        }.onFailure { Log.w("ForkIpc", "setToggle($key) failed", it) }.getOrDefault(false)
}
