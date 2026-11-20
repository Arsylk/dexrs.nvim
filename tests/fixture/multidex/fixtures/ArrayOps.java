package fixtures;

import java.lang.reflect.Array;

public class ArrayOps {
    static final int[] TABLE = new int[]{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12};

    static final long[] LONG_TABLE = new long[]{1L, 2L, 3L, 4L, 5L, 6L, 7L, 8L, 9L, 10L};

    static final String[] NAMES = new String[]{"a", "b", "c", "d", "e", "f"};

    public static boolean[] bools() {
        return new boolean[]{true, false, true, true, false, false, true, false, true};
    }

    public static byte[] bytes() {
        return new byte[]{0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, (byte) 0xFF, 0x7F, (byte) 0x80};
    }

    public static char[] chars() {
        return new char[]{'a', 'b', 'c', 'd', 'e', 'f', 'g', 'é', '\uffff'};
    }

    public static int[] clone(int[] in) {
        return in.clone();
    }

    public static int[] copyReverse(int[] in) {
        int[] out = new int[in.length];
        for (int k = 0; k < in.length; k++) {
            out[in.length - 1 - k] = in[k];
        }
        return out;
    }

    public static double[] doubles() {
        return new double[]{1.0d, 2.0d, 3.0d, 4.0d, 5.0d, 6.0d, 0.125d, -2.5d};
    }

    public static int[] filledNewArray(int a, int b, int c) {
        return new int[]{a, b, c};
    }

    public static int[] filledNewArray5(int a, int b, int c, int d, int e) {
        return new int[]{a, b, c, d, e};
    }

    public static Object[] filledNewArrayObj(Object a, Object b, Object c) {
        return new Object[]{a, b, c};
    }

    public static int[] filledNewArrayRange(int a, int b, int c, int d, int e, int f, int g) {
        return new int[]{a, b, c, d, e, f, g};
    }

    public static String[] filledNewArrayRangeObj(String a, String b, String c, String d, String e, String f) {
        return new String[]{a, b, c, d, e, f};
    }

    public static float[] floats() {
        return new float[]{1.0f, 2.0f, 3.0f, 4.0f, 5.0f, 6.0f, 0.5f, -1.25f};
    }

    public static double getAll(int[] i, long[] l, double[] d, float[] f, Object[] o, boolean[] z, byte[] b, char[] c, short[] s, int idx) {
        int vi = i[idx];
        long vl = l[idx];
        double vd = d[idx];
        float vf = f[idx];
        Object vo = o[idx];
        boolean vz = z[idx];
        byte vb = b[idx];
        char vc = c[idx];
        return (double) ((long) vi + vl) + vd + (double) vf + (double) (vo != null ? 1 : 0) + (double) (vz ? 1 : 0) + (double) vb + (double) vc + (double) s[idx];
    }

    public static int[] ints() {
        return new int[]{1, 2, 3, 5, 8, 13, 21, 34, 55, 89, -144};
    }

    public static int[][] jagged() {
        int[] arr = new int[0];
        return new int[][]{new int[]{1, 2}, new int[]{3, 4, 5}, arr};
    }

    public static int length(int[] a) {
        return a.length;
    }

    public static int lengthObj(String[] a) {
        return a.length;
    }

    public static long[] longs() {
        return new long[]{1L, 2L, 3L, 4L, 5L, 6L, 7L, 8L, 81985529216486895L, -1L};
    }

    public static int[][] multi(int n, int m) {
        int[] arr = new int[]{n, m};
        return (int[][]) Array.newInstance(int.class, arr);
    }

    public static int[][][] multi3() {
        int[] arr = new int[]{2, 3, 4};
        return (int[][][]) Array.newInstance(int.class, arr);
    }

    public static String[][] multiObj(int n) {
        return (String[][]) Array.newInstance(String.class, new int[]{n, 2});
    }

    public static int[] newArray(int n) {
        return new int[n];
    }

    public static Object[] newObjectArray(int n) {
        return new Object[n];
    }

    public static void putAll(int[] i, long[] l, double[] d, float[] f, Object[] o, boolean[] z, byte[] b, char[] c, short[] s, int idx) {
        i[idx] = 1;
        l[idx] = 2L;
        d[idx] = 3.0d;
        f[idx] = 4.0f;
        o[idx] = "five";
        z[idx] = true;
        b[idx] = (byte) 0x06;
        c[idx] = 'g';
        s[idx] = (short) 8;
    }

    public static short[] shorts() {
        return new short[]{(short) 100, (short) 200, (short) 300, (short) 400, (short) 500, (short) 600, (short) -700, Short.MAX_VALUE, Short.MIN_VALUE};
    }

    public static String[] stringArrayClone(String[] in) {
        return in.clone();
    }

    public static int sumMulti(int[][] m) {
        int s = 0;
        for (int[] row : m) {
            for (int i : row) {
                s += i;
            }
        }
        return s;
    }
}
