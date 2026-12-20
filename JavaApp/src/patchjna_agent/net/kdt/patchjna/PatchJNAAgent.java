package net.kdt.patchjna;

import java.io.*;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.IllegalClassFormatException;
import java.lang.instrument.Instrumentation;
import java.lang.reflect.InvocationTargetException;
import java.security.ProtectionDomain;

public class PatchJNAAgent implements ClassFileTransformer {
    public byte[] transform(ClassLoader loader, String className, Class<?> classBeingRedefined,
    ProtectionDomain protectionDomain, byte[] classfileBuffer) throws IllegalClassFormatException {
        byte[] transformeredByteCode = classfileBuffer;
        if (className.equals("com/sun/jna/Platform")) {
            System.out.println("PatchJNAAgent: Replacing class");
            try {
                InputStream inputStream = PatchJNAAgent.class.getClassLoader().getResourceAsStream("com/sun/jna/Platform.class.patch");
                // 修复：available() 只是「当前可无阻塞读取字节数」的估计，对
                // getResourceAsStream 打开的 jar 条目流经常少报 ⇒ readFully
                // 只读满给定数组即返回，补丁字节码被静默截断（半截常量池/
                // 类校验失败，且无任何日志）。改为全量读至 EOF，长度与真实
                // 载荷一致；空载荷时保留原字节码并留痕。
                java.io.ByteArrayOutputStream buf = new java.io.ByteArrayOutputStream();
                byte[] chunk = new byte[8192];
                int n;
                while ((n = inputStream.read(chunk)) != -1) {
                    buf.write(chunk, 0, n);
                }
                byte[] patchedByteCode = buf.toByteArray();
                if (patchedByteCode.length == 0) {
                    System.err.println("PatchJNAAgent: Platform.class.patch is empty, using original bytecode");
                    return classfileBuffer;
                }
                transformeredByteCode = patchedByteCode;
            } catch (Exception e) {
                e.printStackTrace();
            }
        }
        return transformeredByteCode;
    }

    public static void premain(String args, Instrumentation instrumentation) {
        System.out.println("PatchJNAAgent: premain called");
        instrumentation.addTransformer(new PatchJNAAgent());
    }
}
