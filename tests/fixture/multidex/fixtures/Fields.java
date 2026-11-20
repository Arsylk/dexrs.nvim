package fixtures;

import java.io.PrintStream;
import java.lang.reflect.Array;

public class Fields {
    public static byte sb;

    public static char sc;

    public static double sd;

    public static float sf;

    public static int si;

    public static int[] sia;

    public static long sl;

    public static Object so;

    public static short ss;

    public static String sstr;

    public static volatile long svol;

    public static boolean sz;

    public byte b;

    public char c;

    public double d;

    public float f;

    public int i;

    public int[] ia;

    public long l;

    public long[][] lla;

    public Object o;

    public short s;

    public String[] sa;

    public String str;

    transient int trans;

    protected volatile int vol;

    public boolean z;

    public static PrintStream out() {
        return System.out;
    }

    public static int readSystem() {
        return Integer.MAX_VALUE;
    }

    public static double sgetAll() {
        int vi = si;
        long vl = sl;
        float vf = sf;
        double vd = sd;
        boolean vz = sz;
        byte vb = sb;
        char vc = sc;
        short vs = ss;
        double d = (double) ((float) ((long) vi + vl) + vf) + vd + (double) (vz ? 1 : 0) + (double) vb + (double) vc + (double) vs + (double) (so != null ? 1 : 0);
        double d2 = d + (double) sstr.length();
        return d2 + (double) sia.length + (double) svol;
    }

    public static void sincrement() {
        si++;
        sl++;
        sc++;
        ss++;
        sb++;
        sf++;
        sd++;
        sz ^= true;
    }

    public static void sputAll(int i, long l, float f, double d, boolean z, byte b, char c, short s, Object o) {
        si = i;
        sl = l;
        sf = f;
        sd = d;
        sz = z;
        sb = b;
        sc = c;
        ss = s;
        so = o;
        sstr = "static";
        sia = new int[4];
        svol = l;
    }

    public double getAll() {
        int vi = this.i;
        long vl = this.l;
        float vf = this.f;
        double vd = this.d;
        boolean vz = this.z;
        byte vb = this.b;
        char vc = this.c;
        short vs = this.s;
        double d = (double) ((float) ((long) vi + vl) + vf) + vd + (double) (vz ? 1 : 0) + (double) vb + (double) vc + (double) vs + (double) (this.o != null ? 1 : 0);
        double d2 = d + (double) this.ia.length;
        double d3 = d2 + (double) this.sa.length;
        return d3 + (double) this.lla.length + (double) this.vol + (double) this.trans;
    }

    public void increment() {
        this.i++;
        this.l++;
        this.c++;
        this.s++;
        this.b++;
        this.f++;
        this.d++;
        this.z ^= true;
    }

    public void putAll(int i, long l, float f, double d, boolean z, byte b, char c, short s, Object o) {
        this.i = i;
        this.l = l;
        this.f = f;
        this.d = d;
        this.z = z;
        this.b = b;
        this.c = c;
        this.s = s;
        this.o = o;
        this.str = String.valueOf(o);
        this.ia = new int[]{i};
        this.sa = new String[]{this.str};
        int[] arr = new int[]{1, 1};
        this.lla = (long[][]) Array.newInstance(long.class, arr);
        this.vol = i;
        this.trans = i;
    }

    public int readOther(Fields other) {
        return other.i + (int) other.l;
    }
}
