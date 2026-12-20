package engine

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestBuildKiriRunSpecMountsWorkspaceAndMapsWorkdir(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("kiri adapter tests use a POSIX fake docker executable")
	}
	workspace := t.TempDir()
	sub := filepath.Join(workspace, "pkg", "sub")
	if err := os.MkdirAll(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	spec, err := BuildKiriRunSpec(workspace, sub, "echo hi", []string{"SECRET_TOKEN=top-secret", "PLAIN=1"}, "bash", map[string]string{"executor": "kiri", "image": "blackengine-kiri-linux:local"})
	if err != nil {
		t.Fatal(err)
	}
	joined := strings.Join(spec.Args, "\x00")
	for _, want := range []string{"--context\x00kiri", "run\x00--rm", "--platform\x00linux/amd64", "type=bind,source=" + workspace + ",target=/work", "-w\x00/work/pkg/sub", "-e\x00SECRET_TOKEN", "-e\x00PLAIN", "blackengine-kiri-linux:local\x00sh\x00-lc\x00echo hi"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("arguments missing %q: %v", want, spec.Args)
		}
	}
	if strings.Contains(joined, "top-secret") {
		t.Fatalf("secret value leaked into argv: %v", spec.Args)
	}
	if !strings.Contains(strings.Join(spec.Env, "\n"), "SECRET_TOKEN=top-secret") {
		t.Fatalf("secret value missing from docker client env")
	}
	pwshSpec, err := BuildKiriRunSpec(workspace, workspace, "Write-Output 'kiri-ok'", nil, "pwsh", map[string]string{"executor": "kiri", "context": "custom"})
	if err != nil {
		t.Fatal(err)
	}
	pwshJoined := strings.Join(pwshSpec.Args, "\x00")
	if !strings.Contains(pwshJoined, "--context\x00custom") || !strings.Contains(pwshJoined, "ubuntu:22.04\x00pwsh\x00-NoProfile\x00-NonInteractive\x00-Command") {
		t.Fatalf("unexpected pwsh args: %v", pwshSpec.Args)
	}
}

func TestBuildKiriRunSpecRejectsOutsideWorkspace(t *testing.T) {
	workspace := t.TempDir()
	outside := t.TempDir()
	if _, err := BuildKiriRunSpec(workspace, outside, "pwd", nil, "sh", map[string]string{"executor": "kiri"}); err == nil {
		t.Fatal("expected outside-workspace error")
	}
}

func TestExecutorRunKiriInvokesDockerWithWorkspaceAndEnv(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake docker uses a POSIX shell script")
	}
	workspace := t.TempDir()
	bin := t.TempDir()
	fakeDocker := filepath.Join(bin, "docker")
	script := "#!/bin/sh\nprintf 'FAKE_DOCKER_ARGS:%s\\n' \"$*\"\nprintf 'FAKE_DOCKER_ENV:%s\\n' \"$KIRI_TEST_VALUE\"\nexit 0\n"
	if err := os.WriteFile(fakeDocker, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	var lines []string
	err := NewExecutor().RunKiri(context.Background(), "echo container-ok", workspace, workspace, []string{"KIRI_TEST_VALUE=from-step", "DUP_KEY=1", "DUP_KEY=2"}, "sh", map[string]string{"executor": "kiri", "docker_exe": fakeDocker, "image": "blackengine-kiri-windows:local"}, func(line string) {
		lines = append(lines, line)
	})
	if err != nil {
		t.Fatal(err)
	}
	out := strings.Join(lines, "\n")
	if !strings.Contains(out, "FAKE_DOCKER_ARGS:--context kiri run --rm --platform linux/amd64") || !strings.Contains(out, "blackengine-kiri-windows:local sh -lc echo container-ok") {
		t.Fatalf("docker args not forwarded: %q", out)
	}
	if !strings.Contains(out, "FAKE_DOCKER_ENV:from-step") {
		t.Fatalf("step env not forwarded to docker client: %q", out)
	}
	if strings.Count(out, "-e DUP_KEY") != 1 {
		t.Fatalf("duplicate env keys should be collapsed: %q", out)
	}
}