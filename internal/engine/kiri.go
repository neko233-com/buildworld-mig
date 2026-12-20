package engine

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/neko233-com/buildworld/internal/processtree"
)

// IsKiriStep reports whether a step asked for the Kiri container adapter.
// Pipeline steps opt in with `config: { executor: kiri }`.
func IsKiriStep(config map[string]string) bool {
	return strings.EqualFold(strings.TrimSpace(config["executor"]), "kiri")
}

// KiriRunSpec is the deterministic `docker run` invocation for one step.
type KiriRunSpec struct {
	DockerExe string
	Args      []string
	Env       []string
}

// BuildKiriRunSpec translates a workspace shell command into a Kiri container
// command. The workspace is bind-mounted at /work and the step working
// directory becomes the container workdir. Only variable names are passed via
// -e; values travel in the docker client environment so secrets do not appear
// in argv.
func BuildKiriRunSpec(workspace, dir, command string, env []string, shell string, config map[string]string) (KiriRunSpec, error) {
	dockerExe := "docker"
	if override := strings.TrimSpace(config["docker_exe"]); override != "" {
		dockerExe = override
	}
	if strings.TrimSpace(workspace) == "" {
		return KiriRunSpec{}, fmt.Errorf("kiri step: empty workspace")
	}
	absWorkspace, err := filepath.Abs(workspace)
	if err != nil {
		return KiriRunSpec{}, err
	}
	target := absWorkspace
	if strings.TrimSpace(dir) != "" {
		target, err = filepath.Abs(dir)
		if err != nil {
			return KiriRunSpec{}, err
		}
	}
	rel, err := filepath.Rel(absWorkspace, target)
	if err != nil {
		return KiriRunSpec{}, err
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return KiriRunSpec{}, fmt.Errorf("kiri step: working directory %q is outside workspace %q", target, absWorkspace)
	}
	containerWorkdir := "/work"
	if rel != "." {
		containerWorkdir = "/work/" + filepath.ToSlash(rel)
	}
	contextName := strings.TrimSpace(config["context"])
	if contextName == "" {
		contextName = strings.TrimSpace(os.Getenv("KIRI_DOCKER_CONTEXT"))
	}
	if contextName == "" {
		contextName = "kiri"
	}
	image := strings.TrimSpace(config["image"])
	if image == "" {
		image = "ubuntu:22.04"
	}
	platform := strings.TrimSpace(config["platform"])
	if platform == "" {
		platform = "linux/amd64"
	}
	shell = strings.ToLower(strings.TrimSpace(shell))
	var shellArgs []string
	switch shell {
	case "powershell", "ps1", "pwsh":
		shellArgs = []string{"pwsh", "-NoProfile", "-NonInteractive", "-Command", command}
	case "python", "python3":
		shellArgs = []string{"python3", "-c", command}
	case "cmd":
		return KiriRunSpec{}, fmt.Errorf("kiri step: cmd shell is not available in Linux containers")
	default:
		shellArgs = []string{"sh", "-lc", command}
	}
	args := []string{"--context", contextName, "run", "--rm", "--platform", platform,
		"--mount", "type=bind,source=" + absWorkspace + ",target=/work",
		"-w", containerWorkdir}
	// Deduplicate by key (last value wins) so docker receives one -e per
	// variable and the step value wins over inherited duplicates.
	order := []string{}
	values := map[string]string{}
	for _, item := range env {
		key, value, ok := strings.Cut(item, "=")
		if !ok || key == "" {
			continue
		}
		if _, exists := values[key]; !exists {
			order = append(order, key)
		}
		values[key] = value
	}
	mergedEnv := make([]string, 0, len(order))
	for _, key := range order {
		value := values[key]
		mergedEnv = append(mergedEnv, key+"="+value)
		args = append(args, "-e", key)
	}
	args = append(args, image)
	args = append(args, shellArgs...)
	return KiriRunSpec{DockerExe: dockerExe, Args: args, Env: append(os.Environ(), mergedEnv...)}, nil
}

// RunKiri executes one BuildWorld shell step inside a Kiri container.
func (e *Executor) RunKiri(ctx context.Context, command, dir, workspace string, env []string, shell string, config map[string]string, onOutput func(string)) error {
	if strings.TrimSpace(command) == "" {
		return nil
	}
	spec, err := BuildKiriRunSpec(workspace, dir, command, env, shell, config)
	if err != nil {
		return err
	}
	cmd := processtree.CommandContext(ctx, spec.DockerExe, spec.Args...)
	cmd.Env = spec.Env
	return runWithLineWriters(cmd, onOutput)
}