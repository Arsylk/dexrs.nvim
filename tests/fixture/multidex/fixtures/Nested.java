package fixtures;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.Objects;

public class Nested {
    private int outerValue = 5;

    int packageValue = 6;

    int instanceInit = 8;

    static int staticInit = 7;

    public static int callVarargs() {
        return varargs(1, new int[]{2, 3, 4});
    }

    public static int callVarargsEmpty() {
        return varargs(1, new int[0]);
    }

    public static String callVarargsObj(int a, String b) {
        Integer num = a;
        return varargsObj("%d %s", new Object[]{num, b});
    }

    public static String enumName(Color c) {
        return c.name().concat(String.valueOf(c.ordinal()));
    }

    public static int enumSwitch(Color c) {
        switch (c) {
            case RED:
                return 1;
            case GREEN:
                return 2;
            case BLUE:
                return 3;
            case ALPHA:
                return 4;
            default:
                return 0;
        }
    }

    public static Color enumValueOf(String s) {
        return Color.valueOf(s);
    }

    public static List<Map<String, Integer>> generic(List<? extends Number> in) {
        List<Map<String, Integer>> out = new ArrayList();
        for (Number n : in) {
            Map<String, Integer> m = new HashMap();
            m.put(n.toString(), n.intValue());
            out.add(m);
        }
        return out;
    }

    public static int localClass(int seed) {
        class Local {
            int v;

            Local() {
                this.v = seed;
            }

            int doubled() {
                return this.v * 2;
            }
        }
        return new Local().doubled();
    }

    public static <K, V extends Comparable<V>> K maxKey(Map<K, V> m) {
        Iterator<Map.Entry<K, V>> it = m.entrySet().iterator();
        V bestV = null;
        K best = null;
        while (it.hasNext()) {
            Map.Entry<K, V> e = it.next();
            if (!(bestV != null && e.getValue().compareTo(bestV) <= 0)) {
                K best2 = e.getKey();
                V bestV2 = e.getValue();
                bestV = bestV2;
                best = best2;
            }
        }
        return best;
    }

    public static native void nativeStatic(String s, long l);

    public static native double nativeWide(double a, long b);

    public static int useAll(Nested n) {
        Objects.requireNonNull(n);
        int i = n.new Inner().get() + StaticNested.twice(n.packageValue) + localClass(3) + enumSwitch(Color.GREEN);
        return i + n.accept(new StringVisitor()).length() + staticInit + n.instanceInit;
    }

    public static int varargs(int first, int... rest) {
        return rest.length + first;
    }

    public static String varargsObj(String fmt, Object... args) {
        return String.format(fmt, args);
    }

    public <T> T accept(Visitor<T> v) {
        return v.visit(this);
    }

    public Runnable anonymous(final int k) {
        return new Runnable() {
            public void run() {
                Nested nested = Nested.this;
                nested.outerValue += k;
            }
        };
    }

    public Comparable<Nested> anonymousGeneric() {
        return new Comparable<Nested>() {
            public int compareTo(Nested o) {
                return Nested.this.outerValue - o.outerValue;
            }
        };
    }

    public native int nativeMethod(int x);

    public static class Box<T extends Comparable<T>> {
        private T value;

        public T get() {
            return this.value;
        }

        public boolean greater(Box<? extends T> other) {
            return this.value.compareTo(other.value) > 0;
        }

        public void set(T v) {
            this.value = v;
        }
    }

    public enum Color {
        RED(1),
        GREEN(2),
        BLUE(3),
        ALPHA(0);

        public final int code;

        private Color(int code) {
            this.code = code;
        }

        public static Color fromCode(int c) {
            Color[] arr = values();
            int i = arr.length;
            int i2 = 0;
            Color col;
            while (i2 < i) {
                col = arr[i2];
                if (col.code == c) {
                    return col;
                }
                i2++;
            }
            return ALPHA;
        }

        public Color next() {
            Color[] arr = values();
            return arr[(ordinal() + 1) % values().length];
        }
    }

    public static class Comparer implements Comparable<Comparer> {
        final int k;

        public Comparer(int k) {
            this.k = k;
        }

        public int compareTo(Comparer o) {
            return Integer.compare(this.k, o.k);
        }
    }

    public class Inner {
        public int get() {
            return Nested.this.outerValue;
        }

        public Nested outer() {
            return Nested.this;
        }
    }

    public static class StaticNested {
        public int value = 1;

        public static int twice(int x) {
            return x * 2;
        }
    }

    public interface Visitor<T> {
        T visit(Nested n);
    }

    public static class StringVisitor implements Visitor<String> {
        public String visit(Nested n) {
            return "visited";
        }
    }
}
