package fixtures.shapes;

public class Unique {
    public static int callUnique(Unique u) {
        return u.notOverridden();
    }

    public int notOverridden() {
        return 99;
    }
}
