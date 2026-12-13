/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package readiness

import (
	"testing"

	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

func progressing(w Workload, status metav1.ConditionStatus, reason string) Workload {
	w.ProgressingStatus, w.ProgressingReason = status, reason
	return w
}

func TestWorkloadInProgress(t *testing.T) {
	notReady := deploy("api", 2, 2, 1, 2)
	lagging := notReady
	lagging.Generation = 2
	missing := notReady
	missing.Found = false

	tests := []struct {
		name string
		w    Workload
		want bool
	}{
		{"not found yet", missing, true},
		{"generation not observed", lagging, true},
		{"new ReplicaSet rolling out", progressing(notReady, metav1.ConditionTrue, "ReplicaSetUpdated"), true},
		{"new ReplicaSet created", progressing(notReady, metav1.ConditionTrue, "NewReplicaSetCreated"), true},
		{"completed rollout lost a pod", progressing(notReady, metav1.ConditionTrue, "NewReplicaSetAvailable"), false},
		{"progress deadline exceeded", progressing(notReady, metav1.ConditionFalse, "ProgressDeadlineExceeded"), false},
		{"no Progressing condition", notReady, false},
		{"StatefulSet revision update", sts("r1", "r2", 2), true},
		{"StatefulSet at one revision", sts("r2", "r2", 2), false},
		{"StatefulSet without revisions", sts("", "", 2), false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(WorkloadInProgress(tt.w)).To(Equal(tt.want))
		})
	}
}

func TestEvaluateInProgress(t *testing.T) {
	deployedTrue := cond(deployed, statusTrue, "", "")
	manifest := "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: api\n"
	rolling := progressing(deploy("api", 2, 2, 1, 2), metav1.ConditionTrue, "ReplicaSetUpdated")
	lostPod := progressing(deploy("api", 2, 2, 1, 2), metav1.ConditionTrue, "NewReplicaSetAvailable")
	stale := int64(1)
	readyFalse := &metav1.Condition{Type: "Ready", Status: metav1.ConditionFalse, Reason: "Down"}

	tests := []struct {
		name string
		in   Input
		want bool
	}{
		{"child not created", Input{ReadinessCondition: deployed}, true},
		{"no readiness condition yet", Input{Child: child(1, nil, ""), ReadinessCondition: deployed}, true},
		{"condition False before the first release", Input{Child: child(1, nil, "", cond(deployed, statusFalse, "Installing", "")), ReadinessCondition: deployed}, true},
		{"condition False with a release", Input{Child: child(1, nil, manifest, cond(deployed, statusFalse, "Failed", "")), ReadinessCondition: deployed}, false},
		{"condition for an older generation", Input{Child: child(2, &stale, "", deployedTrue), ReadinessCondition: deployed}, true},
		{"Irreconcilable", Input{Child: child(1, nil, "", deployedTrue, cond("Irreconcilable", statusTrue, "", "")), ReadinessCondition: deployed}, false},
		{"workload rolling out", Input{Child: child(1, nil, manifest, deployedTrue), ReadinessCondition: deployed, Workloads: []Workload{rolling}}, true},
		{"workload lost a pod", Input{Child: child(1, nil, manifest, deployedTrue), ReadinessCondition: deployed, Workloads: []Workload{lostPod}}, false},
		{"one rolling, one lost a pod", Input{Child: child(1, nil, manifest, deployedTrue), ReadinessCondition: deployed,
			Workloads: []Workload{rolling, lostPod}}, false},
		{"readiness object not created yet", Input{Child: child(1, nil, manifest, deployedTrue), ReadinessCondition: deployed,
			ConditionObjects: []ConditionObject{condObj(false, nil)}}, true},
		{"readiness object without Ready yet", Input{Child: child(1, nil, manifest, deployedTrue), ReadinessCondition: deployed,
			ConditionObjects: []ConditionObject{condObj(true, nil)}}, true},
		{"readiness object Ready=False", Input{Child: child(1, nil, manifest, deployedTrue), ReadinessCondition: deployed,
			ConditionObjects: []ConditionObject{condObj(true, readyFalse)}}, false},
		{"ready is not in progress", Input{Child: child(1, nil, manifest, deployedTrue), ReadinessCondition: deployed}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(Evaluate(tt.in).InProgress).To(Equal(tt.want))
		})
	}
}
