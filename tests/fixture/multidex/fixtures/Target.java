package fixtures;

public class Target {
    private int hidden = 3;

    static int add(int a, int b) {
        return a + b;
    }

    private String secret() {
        return "s3cret";
    }

    public int visible() {
        return this.hidden;
    }
}
