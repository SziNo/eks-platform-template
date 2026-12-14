# ==========================================================================================
# The default StorageClass: gp3 volumes from the EBS CSI driver (md 9.6).
# A PVC that names no StorageClass (most Helm charts, the smoke test) gets this one.
# Live test 2026-12-14: this file was empty, the cluster had only gp2 and it was NOT the default
# (newer EKS versions no longer mark it), so every such PVC stayed Pending: "no storage class is set".
# ==========================================================================================

resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
    annotations = {
      # Exactly ONE default per cluster. The EKS-created gp2 is not marked as default, so no conflict.
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }

  # The EBS CSI driver (an EKS addon in the infra root, with its Pod Identity role). gp2 still uses the
  # old in-tree provisioner kubernetes.io/aws-ebs, which only forwards to the CSI driver.
  storage_provisioner = "ebs.csi.aws.com"

  parameters = {
    type      = "gp3"  # cheaper per GB than gp2, and 3000 IOPS / 125 MB/s regardless of size
    encrypted = "true" # encrypted at rest with the AWS managed EBS key
  }

  # The volume is created only when a pod using the PVC is scheduled: in THAT pod's availability zone.
  # Immediate would create it in a random AZ, and the pod could not run anywhere else.
  volume_binding_mode = "WaitForFirstConsumer"

  reclaim_policy         = "Delete" # deleting the PVC deletes the EBS volume (no forgotten, billed volumes)
  allow_volume_expansion = true     # a PVC can be made bigger later (only bigger, never smaller)
}
