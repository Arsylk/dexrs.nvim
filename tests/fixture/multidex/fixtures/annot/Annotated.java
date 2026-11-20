package fixtures.annot;

import java.io.IOException;
import java.util.Iterator;
import java.util.List;

@Marker(b = (byte) 0xFF, big = 123456789012L, ch = 'Z', flag = true, id = 7, inner = @Inner(label = "deep", x = 9), ints = {4, 5, 6}, level = Level.HIGH, levels = {Level.MID}, name = "annotated", ratio = 0.75d, s = (short) 300, tags = {"a", "b"}, type = String.class, types = {Annotated.class})
public class Annotated {
    @Inner(x = 2)
    public static final String CONST = "const";

    @Deprecated
    public String deprecatedField;

    @Marker(id = 1)
    public int field;

    @Marker(id = 5)
    public Annotated() {
    }

    public static int annotatedParamsOnly(@Inner(x = 10) int a, @Inner(x = 11) long b, @Inner(x = 12) Object c) {
        return (int) b + a;
    }

    @Deprecated
    public void deprecated() {
    }

    public <T extends Comparable<T>> T max(List<T> xs) throws IOException {
        if (xs.isEmpty()) {
            throw new IOException("empty");
        }
        T best = xs.get(0);
        Iterator<T> it = xs.iterator();
        T best2 = best;
        while (it.hasNext()) {
            T x = it.next();
            if (x.compareTo(best2) > 0) {
                best2 = x;
            }
        }
        return best2;
    }

    @Marker(id = 2, tags = {"m"})
    public int method(@Marker(id = 3) int p, @Inner(x = 4) String q, int unannotated) {
        return q.length() + p + unannotated;
    }

    public int nestedAnnotated() {
        return 3;
    }

    @Marker(id = 8)
    public static class AnnotatedNested {
        @Marker(id = 9)
        public int f;
    }

    public @interface NestedAnno {
        int v() default 0;
    }
}
