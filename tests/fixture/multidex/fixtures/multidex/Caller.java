package fixtures.multidex;

public class Caller {
    public static int call() {
        return Callee.compute(21);
    }

    public static String callField() {
        return "callee";
    }

    public static int callInstance(Callee c) {
        return c.instanceCompute(1);
    }

    public static int dupMagic() {
        return 1;
    }

    public static Callee make() {
        return new Callee();
    }

    public static String whichDup() {
        return Dup.which();
    }
}
